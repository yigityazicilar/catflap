package main

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func public(t *testing.T) string {
	t.Helper()
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal("key generation")
	}
	return "nodekey:" + hex.EncodeToString(k.PublicKey().Bytes())
}

const future = "2098-01-01T00:00:00Z"

func policyFor(quota, rate int, expiry string, keys ...string) string {
	s := fmt.Sprintf("entitlement demo %s %d %d\n", expiry, quota, rate)
	for _, k := range keys {
		s += "register demo " + future + " " + k + "\n"
	}
	return s
}

func TestPolicyRejectsInvalidSnapshot(t *testing.T) {
	a, b := public(t), public(t)
	for name, input := range map[string]string{
		"quota": policyFor(1, 2, future, a, b), "duplicateKey": policyFor(2, 2, future, a) + strings.ReplaceAll(policyFor(1, 2, future, a), "demo", "other"),
		"duplicateEntitlement": policyFor(2, 2, future) + policyFor(1, 1, future), "unknownAccount": "register missing " + future + " " + a,
		"zeroKey": policyFor(1, 1, future, "nodekey:"+strings.Repeat("0", 64)), "wrongType": policyFor(1, 1, future, "not-a-public-key"),
		"invalidExpiry": policyFor(1, 1, "never", a), "invalidRate": policyFor(1, 0, future), "unknownDirective": "allow-all",
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := parsePolicy([]byte(input), time.Now()); err == nil {
				t.Fatal("accepted invalid snapshot")
			} else if strings.Contains(err.Error(), a) || strings.Contains(err.Error(), "not-a-public-key") {
				t.Fatal("echoed registration input")
			}
		})
	}
}

func TestConcurrentRollingLimitSharedByEntitlement(t *testing.T) {
	a, b := public(t), public(t)
	now := time.Now()
	clock := func() time.Time { return now }
	p, err := parsePolicy([]byte(policyFor(2, 3, future, a, b)), now)
	if err != nil {
		t.Fatal(err)
	}
	var count atomic.Int32
	var wg sync.WaitGroup
	start := make(chan struct{})
	for i := range 20 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			if p.admit([]string{a, b}[i%2], clock) {
				count.Add(1)
			}
		}()
	}
	close(start)
	wg.Wait()
	if count.Load() != 3 {
		t.Fatalf("allowed %d, want 3", count.Load())
	}
	now = now.Add(59 * time.Second)
	if p.admit(a, clock) {
		t.Fatal("window reopened early")
	}
	now = now.Add(time.Second)
	if !p.admit(b, clock) {
		t.Fatal("window did not reopen")
	}
}

func TestRegistrationAndEntitlementDeadlines(t *testing.T) {
	k := public(t)
	now := time.Now().UTC().Truncate(time.Second)
	deadline := now.Add(5 * time.Second).Format(time.RFC3339)
	for _, src := range []string{policyFor(1, 5, deadline, k), strings.Replace(policyFor(1, 5, future, k), "register demo "+future, "register demo "+deadline, 1)} {
		p, err := parsePolicy([]byte(src), now)
		if err != nil {
			t.Fatal(err)
		}
		if !p.admit(k, func() time.Time { return now.Add(4 * time.Second) }) || p.admit(k, func() time.Time { return now.Add(5 * time.Second) }) {
			t.Fatal("wrong expiry boundary")
		}
		p, err = parsePolicy([]byte(src), now.Add(6*time.Second))
		if err != nil || p.admit(k, func() time.Time { return now }) {
			t.Fatal("restart resurrected an already expired grant")
		}
	}
}

func TestCallbackContract(t *testing.T) {
	k := public(t)
	p, err := parsePolicy([]byte(policyFor(1, 1, future, k)), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	host := "127.0.0.1:12345"
	h := p.handler(host)
	body := `{"NodePublic":"` + k + `","Source":"127.0.0.1"}`
	for _, tc := range []struct {
		name, method, path, body string
		code                     int
		allow                    bool
	}{
		{"noAdmin", "POST", "/register", body, 404, false}, {"wrongVerb", "GET", "/admit", body, 405, false},
		{"trailing", "POST", "/admit", body + "{}", 400, false}, {"duplicate", "POST", "/admit", strings.Replace(body, "{", `{"Source":"::1",`, 1), 400, false},
		{"overSize", "POST", "/admit", body + strings.Repeat(" ", 513), 400, false}, {"unknownField", "POST", "/admit", strings.Replace(body, "{", `{"Allow":true,`, 1), 400, false},
		{"missingKey", "POST", "/admit", `{"Source":"::1"}`, 400, false}, {"badIP", "POST", "/admit", strings.Replace(body, "127.0.0.1", "invalid", 1), 400, false},
		{"unknownKey", "POST", "/admit", strings.Replace(body, k, public(t), 1), 200, false}, {"registered", "POST", "/admit", body, 200, true}, {"limit", "POST", "/admit", body, 200, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := httptest.NewRequest(tc.method, "http://"+host+tc.path, strings.NewReader(tc.body))
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			if w.Code != tc.code || w.Body.String() != fmt.Sprintf(`{"Allow":%t}`, tc.allow) {
				t.Fatalf("callback returned unexpected status %d or decision", w.Code)
			}
		})
	}
}

func TestPrivatePolicyOnly(t *testing.T) {
	d := t.TempDir()
	os.Chmod(d, 0700)
	p := filepath.Join(d, "policy")
	if run([]string{"check", p}) == nil {
		t.Fatal("accepted missing policy")
	}
	if err := os.WriteFile(p, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{"check", p}); err != nil {
		t.Fatal(err)
	}
	os.Chmod(p, 0644)
	if run([]string{"check", p}) == nil {
		t.Fatal("accepted shared file")
	}
	os.Chmod(p, 0600)
	link := filepath.Join(d, "link")
	if err := os.Symlink(p, link); err != nil {
		t.Fatal(err)
	}
	if run([]string{"check", link}) == nil {
		t.Fatal("accepted symlink")
	}
	os.Chmod(d, 0755)
	if run([]string{"check", p}) == nil {
		t.Fatal("accepted shared directory")
	}
}
