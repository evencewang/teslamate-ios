package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func testPhone(t *testing.T, s *controls) *ecdsa.PrivateKey {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := key.PublicKey.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(t.TempDir(), "approval.pub")
	if err = os.WriteFile(p, []byte(base64.StdEncoding.EncodeToString(raw)), 0400); err != nil {
		t.Fatal(err)
	}
	s.key, err = loadApprovalKey(p)
	if err != nil || !s.key.public.Equal(&key.PublicKey) {
		t.Fatal("public key round-trip failed")
	}
	s.host = "cars.example.org"
	s.domain = "keys.example.org"
	s.car = 1
	return key
}

func signTest(t *testing.T, s *controls, key *ecdsa.PrivateKey, r request) request {
	t.Helper()
	r.Nonce = s.pending.nonce
	digest := sha256.Sum256(s.approvalMessage(s.pending, r))
	sig, err := ecdsa.SignASN1(rand.Reader, key, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	r.Signature = base64.StdEncoding.EncodeToString(sig)
	return r
}

func TestOnlyPinnedPublicKeys(t *testing.T) {
	p := filepath.Join(t.TempDir(), "approval.pub")
	for _, data := range []string{"", strings.Repeat("?", 88), base64.StdEncoding.EncodeToString(make([]byte, 65))} {
		if err := os.WriteFile(p, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(p, 0400); err != nil {
			t.Fatal(err)
		}
		if _, err := loadApprovalKey(p); err == nil {
			t.Fatal("accepted invalid key")
		}
		if err := os.Remove(p); err != nil {
			t.Fatal(err)
		}
	}
	s := controls{}
	key := testPhone(t, &s)
	raw, _ := key.PublicKey.Bytes()
	if err := os.WriteFile(p, []byte(base64.StdEncoding.EncodeToString(raw)), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadApprovalKey(p); err == nil {
		t.Fatal("accepted writable key")
	}
	if err := os.Chmod(p, 0400); err != nil {
		t.Fatal(err)
	}
	link := p + ".link"
	if err := os.Symlink(p, link); err != nil {
		t.Fatal(err)
	}
	if _, err := loadApprovalKey(link); err == nil {
		t.Fatal("accepted symlink")
	}
}

// Also asserted by FleetStoreTests, independent of either implementation's signer.
func TestPhoneApprovalWireFormat(t *testing.T) {
	s := controls{host: "cars.example.org", domain: "keys.example.org", car: 7,
		key: approvalKey{id: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="}}
	for _, tc := range []struct {
		op, action string
		value      int
		want       string
	}{
		{"finish", "", 0, "SZq87NLr9lzt5H+itfVq6AggVak7ujxwgM2O5pdx+9Y="},
		{"command", "temperature", 215, "zCLfG0hTBNTtBpojw3cE21l8i3mvyYCql0pp88mF45s="},
	} {
		ticket := intent{nonce: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8", expires: time.Unix(1900000000, 0), operation: tc.op, action: tc.action, value: tc.value}
		r := request{Operation: tc.op, Car: 7}
		if tc.op == "finish" {
			r.State, r.Code = strings.Repeat("a", 43), "a+b"
		}
		digest := sha256.Sum256(s.approvalMessage(ticket, r))
		if base64.StdEncoding.EncodeToString(digest[:]) != tc.want {
			t.Fatalf("wire format %s", tc.op)
		}
	}
}

func TestAllMutationsRequireOneFreshDeviceSignature(t *testing.T) {
	ctx := context.Background()
	for _, op := range []string{"start", "finish", "disconnect", "command"} {
		t.Run(op, func(t *testing.T) {
			active := op == "disconnect" || op == "command"
			account := &fixtureAccount{active: active}
			sends := 0
			s := &controls{account: account, send: func(context.Context, string, string, int) error { sends++; return nil }}
			key := testPhone(t, s)
			other := testPhone(t, &controls{})
			r := request{Operation: op, Car: 1}
			if op == "command" {
				r.Action, r.Value = "unlock", new(int)
			}
			if op == "finish" {
				r.State, r.Code = strings.Repeat("a", 43), "synthetic"
			}
			issue := func(k *ecdsa.PrivateKey) request {
				t.Helper()
				c := request{Operation: "challenge", Purpose: op, Car: 1, Action: r.Action, Value: r.Value}
				if _, err := s.run(ctx, "owner", c); err != nil {
					t.Fatal(err)
				}
				return signTest(t, s, k, r)
			}
			deny := func(call request) {
				t.Helper()
				if _, err := s.run(ctx, "owner", call); err == nil || account.attempts != 0 || sends != 0 || account.active != active || account.changes != 0 {
					t.Fatal("unapproved side effect")
				}
			}
			deny(r)
			deny(issue(other))
			bad := issue(key)
			bad.Signature = "invalid"
			deny(bad)
			bad = issue(key)
			bad.Signature = ""
			deny(bad)
			bad = issue(key)
			bad.Car = 2
			deny(bad)
			bad = issue(key)
			s.host = "different.example.org"
			deny(bad)
			s.host = "cars.example.org"
			bad = issue(key)
			s.domain = "different.example.org"
			deny(bad)
			s.domain = "keys.example.org"
			bad = issue(key)
			s.pending = intent{}
			deny(bad)
			bad = issue(key)
			s.pending.expires = time.Now().Add(-time.Second)
			deny(bad)
			bad = issue(key)
			if op == "command" {
				bad.Action = "lock"
			} else {
				bad.Operation = "command"
				bad.Action = "unlock"
				bad.Value = new(int)
			}
			deny(bad)
			if op == "finish" {
				bad = issue(key)
				bad.Code = "other"
				deny(bad)
				bad = issue(key)
				bad.State = strings.Repeat("b", 43)
				deny(bad)
			}
			valid := issue(key)
			if _, err := s.run(ctx, "owner", valid); err != nil {
				t.Fatal(err)
			}
			if _, err := s.run(ctx, "owner", valid); err == nil {
				t.Fatal("approval reused")
			}
			if op == "command" {
				if sends != 1 || account.attempts != 1 {
					t.Fatal("incorrect dispatch count")
				}
			} else if account.changes != 1 || sends != 0 || account.attempts != 0 {
				t.Fatal("incorrect authorization effect")
			}
		})
	}
}
