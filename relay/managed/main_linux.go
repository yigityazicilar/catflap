// Command managed-relay supervises exactly one non-meshed pinned derper.
package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"runtime"
	"syscall"
	"time"
)

func private(info os.FileInfo) bool {
	return info.Mode().Perm()&0077 == 0 && info.Sys().(*syscall.Stat_t).Uid == uint32(os.Geteuid())
}

func snapshot(path string) ([]byte, error) {
	// Trusted ancestors; refuse a replaced, shared or symlinked state directory
	// or policy. Nonblocking open means a mistaken FIFO cannot stall revocation.
	errUnsafe := errors.New("policy unavailable or not private")
	d, err := os.Lstat(filepath.Dir(path))
	if err != nil || !d.IsDir() || !private(d) {
		return nil, errUnsafe
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, errUnsafe
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || !private(info) || info.Size() > maxPolicyBytes {
		return nil, errUnsafe
	}
	data, err := io.ReadAll(io.LimitReader(f, maxPolicyBytes+1))
	if err != nil || len(data) > maxPolicyBytes {
		return nil, errUnsafe
	}
	return data, nil
}

var hostnamePattern = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$`)

// One generation. On change or error, kill AND wait for the actual process;
// never keep a previous policy live, never start an overlapping generation.
func serve(ctx context.Context, state, binary, hostname, listen string) error {
	addr, err := netip.ParseAddrPort(listen)
	if err != nil || addr.Port() == 0 || !hostnamePattern.MatchString(hostname) || !filepath.IsAbs(binary) || !filepath.IsAbs(state) {
		return errors.New("invalid service arguments")
	}
	// Serialize generations even if a second invocation chooses a different
	// relay port. The kernel releases this lock on supervisor exit.
	dir, err := os.OpenFile(state, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return errors.New("cannot open state directory")
	}
	defer dir.Close()
	if err := syscall.Flock(int(dir.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.New("state directory unavailable or in use")
	}
	policyPath := filepath.Join(state, "policy")
	original, err := snapshot(policyPath)
	if err != nil {
		return err
	}
	p, err := parsePolicy(original, time.Now())
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return errors.New("cannot bind admission listener")
	}
	host := ln.Addr().String()
	h := &http.Server{Handler: p.handler(host), ReadTimeout: 2 * time.Second, WriteTimeout: 2 * time.Second, IdleTimeout: 5 * time.Second, MaxHeaderBytes: 4096, ErrorLog: log.New(io.Discard, "", 0)}
	defer h.Close()
	defer ln.Close()
	httpDone := make(chan error, 1)
	go func() { httpDone <- h.Serve(ln) }()

	// No flag passthrough, dev mode, mesh/SETEC, proxy env, default config,
	// ACME, STUN or public admin listener. derper may log request/key material:
	// keep both its output streams on /dev/null (exec.Cmd's nil default).
	cmd := exec.Command(binary, "-a="+listen, "-hostname="+hostname, "-certmode=manual", "-certdir="+state,
		"-c="+filepath.Join(state, "derper.json"), "-http-port=-1", "-stun=false", "-home=blank", "-mesh-psk-file=", "-mesh-with=",
		"-verify-client-url=http://"+host+"/admit", "-verify-client-url-fail-open=false", "-accept-connection-limit=20", "-accept-connection-burst=40")
	cmd.Dir = state
	cmd.Env = []string{"HOME=" + state, "GOTRACEBACK=none"}
	// Linux associates the death signal with the creating thread. Keep it
	// alive until Wait, including on normal controller shutdown.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	if cmd.Start() != nil {
		return errors.New("cannot start relay")
	}
	done := make(chan struct{})
	go func() { cmd.Wait(); close(done) }()
	defer func() { cmd.Process.Kill(); <-done }()

	tick := time.NewTicker(250 * time.Millisecond)
	defer tick.Stop()
	var expiry <-chan time.Time
	if !p.nextExpiry.IsZero() {
		timer := time.NewTimer(time.Until(p.nextExpiry))
		defer timer.Stop()
		expiry = timer.C
	}
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-httpDone:
			return errors.New("admission listener stopped")
		case <-done:
			return errors.New("relay exited")
		case <-expiry:
			return errors.New("registration expired; generation stopped")
		case <-tick.C:
			data, err := snapshot(policyPath)
			if err != nil || !bytes.Equal(data, original) {
				return errors.New("policy changed or unavailable; generation stopped")
			}
			if !p.nextExpiry.IsZero() && !time.Now().Before(p.nextExpiry) {
				return errors.New("registration expired; generation stopped")
			}
		}
	}
}

func run(args []string) error {
	if len(args) == 2 && args[0] == "check" {
		data, err := snapshot(args[1])
		if err != nil {
			return err
		}
		_, err = parsePolicy(data, time.Now())
		return err
	}
	usage := errors.New("usage: managed-relay check FILE | serve -state DIR -derper BIN -hostname NAME [-listen IP:PORT]")
	if len(args) == 0 || args[0] != "serve" {
		return usage
	}
	f := flag.NewFlagSet("serve", flag.ContinueOnError)
	f.SetOutput(io.Discard)
	state := f.String("state", "", "private state directory")
	derper := f.String("derper", "", "pinned derper binary")
	host := f.String("hostname", "", "manual TLS hostname")
	listen := f.String("listen", "127.0.0.1:8443", "relay address")
	if f.Parse(args[1:]) != nil || f.NArg() != 0 {
		return usage
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGHUP, syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	return serve(ctx, *state, *derper, *host, *listen)
}

func main() {
	syscall.Umask(0077)
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
