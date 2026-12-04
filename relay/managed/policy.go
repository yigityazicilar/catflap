package main

import (
	"bufio"
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const maxPolicyBytes = 256 << 10

var label = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,47}$`)

type entitlement struct {
	expires                      time.Time
	quota, registered, perMinute int
	admissions                   []time.Time
}

type grant struct {
	account *entitlement
	until   time.Time // earlier of registration and entitlement expiry
}

type policy struct {
	mu         sync.Mutex
	keys       map[string]grant
	nextExpiry time.Time
}

// Only a canonical, usable X25519 public key is a registration. Validate with
// the standard library, including its rejection of low-order public inputs.
func validPublic(s string, validator *ecdh.PrivateKey) bool {
	raw, ok := strings.CutPrefix(s, "nodekey:")
	if !ok || len(raw) != 64 || raw != strings.ToLower(raw) {
		return false
	}
	b, err := hex.DecodeString(raw)
	if err != nil {
		return false
	}
	pub, err := ecdh.X25519().NewPublicKey(b)
	if err != nil {
		return false
	}
	_, err = validator.ECDH(pub)
	return err == nil
}

func positive(s string) (int, bool) {
	n, err := strconv.Atoi(s)
	return n, err == nil && n >= 1 && n <= 1024
}

func parsePolicy(data []byte, now time.Time) (*policy, error) {
	if len(data) > maxPolicyBytes {
		return nil, errors.New("policy exceeds size limit")
	}
	p := &policy{keys: make(map[string]grant)}
	accounts := make(map[string]*entitlement)
	seen := make(map[string]bool)
	validator, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, errors.New("cannot initialize key validation")
	}
	s := bufio.NewScanner(bytes.NewReader(data))
	for line := 1; s.Scan(); line++ {
		fields := strings.Fields(s.Text())
		if len(fields) == 0 || strings.HasPrefix(fields[0], "#") {
			continue
		}
		// Report positions, never values (a mis-pasted private key is possible).
		invalid := fmt.Errorf("invalid policy at line %d", line)
		switch fields[0] {
		case "entitlement":
			if len(fields) != 5 || !label.MatchString(fields[1]) || accounts[fields[1]] != nil {
				return nil, invalid
			}
			expiry, err := time.Parse(time.RFC3339, fields[2])
			quota, qok := positive(fields[3])
			rate, rok := positive(fields[4])
			if err != nil || !qok || !rok {
				return nil, invalid
			}
			accounts[fields[1]] = &entitlement{expires: expiry, quota: quota, perMinute: rate}
		case "register":
			if len(fields) != 4 {
				return nil, invalid
			}
			a := accounts[fields[1]]
			k := fields[3]
			until, err := time.Parse(time.RFC3339, fields[2])
			if a == nil || err != nil || a.registered >= a.quota || seen[k] || !validPublic(k, validator) {
				return nil, invalid
			}
			a.registered++
			seen[k] = true
			if a.expires.Before(until) {
				until = a.expires
			}
			if now.Before(until) {
				p.keys[k] = grant{a, until}
				if p.nextExpiry.IsZero() || until.Before(p.nextExpiry) {
					p.nextExpiry = until
				}
			}
		default:
			return nil, invalid
		}
	}
	if s.Err() != nil {
		return nil, errors.New("unreadable policy line")
	}
	return p, nil
}

func (p *policy) admit(key string, clock func() time.Time) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	// Sample inside the lock: concurrent callback arrival order isn't clock order.
	now := clock()
	g, ok := p.keys[key]
	if !ok || !now.Before(g.until) {
		return false
	}
	a := g.account
	for len(a.admissions) > 0 && now.Sub(a.admissions[0]) >= time.Minute {
		a.admissions = a.admissions[1:]
	}
	if len(a.admissions) >= a.perMinute {
		return false
	}
	a.admissions = append(a.admissions, now)
	return true
}
