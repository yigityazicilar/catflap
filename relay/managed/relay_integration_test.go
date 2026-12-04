//go:build linux && integration

package main

import (
	"bufio"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"tailscale.com/derp"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// Only verify.sh supplies this environment after unsharing both networks and
// PIDs. Never fall back to fixtures on the host or to a public relay.
func requireIsolated(t *testing.T) {
	t.Helper()
	parent := os.Getenv("MANAGED_PARENT_NETNS")
	ns, err := os.Readlink("/proc/self/ns/net")
	ifs, iferr := net.Interfaces()
	if err != nil || parent == "" || ns == parent || iferr != nil || len(ifs) != 1 || ifs[0].Name != "lo" || ifs[0].Flags&net.FlagUp == 0 {
		t.Fatal("fresh loopback-only namespace required; use verify.sh")
	}
}

type fixture struct {
	state, addr string
	tls         *tls.Config
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	requireIsolated(t)
	d := t.TempDir()
	if os.Chmod(d, 0700) != nil {
		t.Fatal("private fixture directory")
	}
	// Local CA/trust anchor for this test only. Never disable TLS verification.
	cert := filepath.Join(d, "relay.test.crt")
	secret := filepath.Join(d, "relay.test.key")
	cmd := exec.Command("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-noenc", "-days", "1", "-subj", "/CN=relay.test", "-addext", "subjectAltName=DNS:relay.test", "-out", cert, "-keyout", secret)
	if cmd.Run() != nil {
		t.Fatal("test TLS identity generation failed")
	}
	pem, err := os.ReadFile(cert)
	pool := x509.NewCertPool()
	if err != nil || !pool.AppendCertsFromPEM(pem) {
		t.Fatal("test trust anchor")
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal("test port")
	}
	addr := ln.Addr().String()
	ln.Close()
	return &fixture{d, addr, &tls.Config{RootCAs: pool, ServerName: "relay.test", MinVersion: tls.VersionTLS12}}
}
func (f *fixture) replace(t *testing.T, contents string) {
	t.Helper()
	next := filepath.Join(f.state, "policy.next")
	if err := os.WriteFile(next, []byte(contents), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(next, filepath.Join(f.state, "policy")); err != nil {
		t.Fatal(err)
	}
}

type generation struct {
	cmd  *exec.Cmd
	done chan struct{}
	err  error
}

func (f *fixture) start(t *testing.T) *generation {
	t.Helper()
	cmd := exec.Command(os.Getenv("MANAGED_BIN"), "serve", "-derper", os.Getenv("DERPER"), "-state", f.state, "-hostname", "relay.test", "-listen", f.addr)
	g := &generation{cmd: cmd, done: make(chan struct{})}
	if err := cmd.Start(); err != nil {
		t.Fatal("controller start failed")
	}
	go func() { g.err = cmd.Wait(); close(g.done) }()
	t.Cleanup(func() {
		cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-g.done:
		case <-time.After(2 * time.Second):
			cmd.Process.Kill()
			<-g.done
			t.Error("controller required forced cleanup")
		}
	})
	return g
}
func (g *generation) stopped(t *testing.T) {
	t.Helper()
	select {
	case <-g.done:
	case <-time.After(5 * time.Second):
		t.Fatal("old relay generation did not exit")
	}
}
func (f *fixture) ready(t *testing.T, g *generation) {
	t.Helper()
	end := time.Now().Add(4 * time.Second)
	for time.Now().Before(end) {
		select {
		case <-g.done:
			t.Fatal("controller exited before TLS ready")
		default:
		}
		c, err := tls.DialWithDialer(&net.Dialer{Timeout: 200 * time.Millisecond}, "tcp", f.addr, f.tls)
		if err == nil {
			c.Close()
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("TLS listener not ready")
}

// derp.Client resets deadlines inside Recv. Cap each read so a hung peer
// fails the test instead of counting as a denial or a disconnect.
type bounded struct{ net.Conn }

func (c bounded) SetReadDeadline(deadline time.Time) error {
	limit := time.Now().Add(8 * time.Second)
	if deadline.After(limit) {
		deadline = limit
	}
	return c.Conn.SetReadDeadline(deadline)
}

func (f *fixture) session(t *testing.T, k key.NodePrivate, allow bool) *derp.Client {
	t.Helper()
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 2 * time.Second}, "tcp", f.addr, f.tls)
	if err != nil {
		t.Fatal("TLS handshake failed (not an admission denial)")
	}
	t.Cleanup(func() { conn.Close() })
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err = fmt.Fprint(conn, "GET /derp HTTP/1.1\r\nHost: relay.test\r\nConnection: Upgrade\r\nUpgrade: DERP\r\n\r\n"); err != nil {
		t.Fatal("upgrade write")
	}
	rw := bufio.NewReadWriter(bufio.NewReader(conn), bufio.NewWriter(conn))
	resp, err := http.ReadResponse(rw.Reader, nil)
	if err != nil || resp.StatusCode != 101 {
		t.Fatal("DERP upgrade failed (not an admission denial)")
	}
	c, err := derp.NewClient(k, bounded{conn}, rw, logger.Discard)
	if err != nil {
		t.Fatal("failed before client proof was sent")
	}
	conn.SetWriteDeadline(time.Time{})
	m, err := c.Recv()
	if allow {
		if _, ok := m.(derp.ServerInfoMessage); err != nil || !ok {
			t.Fatal("registered session did not receive authenticated server info")
		}
		return c
	}
	if !disconnected(err) {
		t.Fatal("expected closed connection after proof, not welcome or timeout")
	}
	return nil
}
func disconnected(err error) bool {
	return errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, syscall.ECONNRESET)
}
func requireClosed(t *testing.T, c *derp.Client) {
	t.Helper()
	for range 8 {
		_, err := c.Recv()
		if disconnected(err) {
			return
		}
		if err != nil {
			break
		}
	}
	t.Fatal("previously admitted connection was not closed")
}
func transfer(t *testing.T, from, to *derp.Client) {
	t.Helper()
	const body = "managed-relay synthetic transfer"
	if err := from.Send(to.PublicKey(), []byte(body)); err != nil {
		t.Fatal("send failed")
	}
	for range 8 {
		m, err := to.Recv()
		if err != nil {
			t.Fatal("receive failed")
		}
		if packet, ok := m.(derp.ReceivedPacket); ok {
			if packet.Source != from.PublicKey() || string(packet.Data) != body {
				t.Fatal("wrong source or payload")
			}
			return
		}
	}
	t.Fatal("no payload received")
}

func TestRealDERPRotationAndActiveRevocation(t *testing.T) {
	f := newFixture(t)
	old, peer, next, unknown := key.NewNode(), key.NewNode(), key.NewNode(), key.NewNode()
	f.replace(t, policyFor(2, 3, future, old.Public().String(), peer.Public().String()))
	g := f.start(t)
	f.ready(t, g)
	f.session(t, unknown, false)
	a, b := f.session(t, old, true), f.session(t, peer, true)
	transfer(t, a, b)
	// Change policy while the proven working session is still up. No signals
	// from the test: the operator's actual policy watcher must do the work.
	f.replace(t, policyFor(2, 2, future, next.Public().String(), peer.Public().String()))
	g.stopped(t)
	requireClosed(t, a)
	requireClosed(t, b)
	g = f.start(t)
	f.ready(t, g)
	f.session(t, old, false)
	x, y := f.session(t, next, true), f.session(t, peer, true)
	transfer(t, x, y)
	f.session(t, next, false) // entitlement-wide rate
	// Whole-entitlement removal is a deny-all generation, not a parse error.
	f.replace(t, "")
	g.stopped(t)
	requireClosed(t, x)
	g = f.start(t)
	f.ready(t, g)
	f.session(t, next, false)
	f.session(t, peer, false)
}

func TestRealDERPActiveExpiryAndBadPolicy(t *testing.T) {
	f := newFixture(t)
	k, stay := key.NewNode(), key.NewNode()
	expires := time.Now().Add(3 * time.Second).UTC().Format(time.RFC3339Nano)
	f.replace(t, policyFor(1, 3, expires, k.Public().String())+"entitlement other "+future+" 1 3\nregister other "+future+" "+stay.Public().String()+"\n")
	g := f.start(t)
	f.ready(t, g)
	x, y := f.session(t, k, true), f.session(t, stay, true)
	transfer(t, x, y)
	g.stopped(t)
	requireClosed(t, x)
	g = f.start(t)
	f.ready(t, g)
	f.session(t, k, false)
	y = f.session(t, stay, true)
	f.replace(t, "invalid directive\n")
	g.stopped(t)
	requireClosed(t, y)
	g = f.start(t)
	g.stopped(t)
	if g.err == nil {
		t.Fatal("invalid policy returned success")
	}
}

func TestRealDERPControllerFailure(t *testing.T) {
	f := newFixture(t)
	k := key.NewNode()
	f.replace(t, policyFor(1, 10, future, k.Public().String()))
	g := f.start(t)
	f.ready(t, g)
	a := f.session(t, k, true)
	// The pinned derper defaults to fail-open when the callback is unreachable.
	// Suspend only the callback process to exercise that exact failure branch.
	if g.cmd.Process.Signal(syscall.SIGSTOP) != nil {
		t.Fatal("could not suspend callback")
	}
	defer g.cmd.Process.Signal(syscall.SIGCONT)
	f.session(t, key.NewNode(), false)
	// SIGKILL cannot run deferred shutdown; kernel parent-death coupling must
	// close the old TLS/DERP connection without help from the controller.
	if g.cmd.Process.Kill() != nil {
		t.Fatal("could not stop controller")
	}
	g.stopped(t)
	requireClosed(t, a)
}
