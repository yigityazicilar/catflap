package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/netip"
	"time"
)

// tailcfg.DERPAdmitClientRequest in the pinned module. Only accept its two
// fields, exactly once, and exactly one object. Source is not an identity.
func requestKey(r io.Reader) (string, bool) {
	d := json.NewDecoder(r)
	if tok, err := d.Token(); err != nil || tok != json.Delim('{') {
		return "", false
	}
	var key, source string
	seenKey, seenSource := false, false
	for d.More() {
		field, err := d.Token()
		if err != nil {
			return "", false
		}
		switch field {
		case "NodePublic":
			if seenKey || d.Decode(&key) != nil {
				return "", false
			}
			seenKey = true
		case "Source":
			if seenSource || d.Decode(&source) != nil {
				return "", false
			}
			seenSource = true
		default:
			return "", false
		}
	}
	if tok, err := d.Token(); err != nil || tok != json.Delim('}') {
		return "", false
	}
	if _, err := d.Token(); err != io.EOF {
		return "", false
	}
	ip, err := netip.ParseAddr(source)
	return key, seenKey && seenSource && key != "" && err == nil && ip.Zone() == ""
}

func (p *policy) handler(host string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		status, allow := http.StatusBadRequest, false
		switch {
		case r.Host != host || r.URL.RequestURI() != "/admit" || r.Header.Get("Origin") != "":
			status = http.StatusNotFound
		case r.Method != http.MethodPost:
			status = http.StatusMethodNotAllowed
		default:
			key, ok := requestKey(http.MaxBytesReader(w, r.Body, 512))
			if ok {
				status, allow = http.StatusOK, p.admit(key, time.Now)
			}
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(status)
		if allow {
			io.WriteString(w, `{"Allow":true}`)
		} else {
			io.WriteString(w, `{"Allow":false}`)
		}
	})
}
