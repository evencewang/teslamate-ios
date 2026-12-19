package main

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

type fixtureAccount struct {
	active   bool
	attempts int
	delay    bool
}

func (f *fixtureAccount) linked(string) bool { return f.active }
func (f *fixtureAccount) start(string) (string, error) {
	return "https://auth.tesla.com/oauth2/v3/authorize", nil
}
func (f *fixtureAccount) finish(context.Context, string, string, string) error {
	f.active = true
	return nil
}
func (f *fixtureAccount) access(ctx context.Context, _ string) (string, error) {
	f.attempts++
	if f.delay {
		<-ctx.Done()
	}
	return "temporary-test", nil
}
func (f *fixtureAccount) disconnect(string) error { f.active = false; return nil }

func TestExpiryDuringRefreshStopsDispatch(t *testing.T) {
	account := &fixtureAccount{active: true, delay: true}
	s := controls{account: account, send: func(context.Context, string, string, int) error {
		t.Fatal("dispatched expired command")
		return nil
	}}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	s.pending = intent{"test", "sample", "lock", 0, time.Now().Add(25 * time.Millisecond)}
	_, err := s.run(ctx, "test", request{Operation: "command", Action: "lock", Nonce: "sample", Value: new(int)})
	checkOAuthError(t, err, "expired")
	if account.attempts != 1 || ctx.Err() != nil {
		t.Fatal("refresh did not use the confirmation deadline")
	}
}

func TestCommandsRequireOwnerFreshIntentAndExactTarget(t *testing.T) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, nil)
	if err != nil {
		t.Fatal(err)
	}
	const issuer = "https://sample.cloudflareaccess.com"
	verifier := oidc.NewVerifier(issuer, &oidc.StaticKeySet{PublicKeys: []crypto.PublicKey{key.Public()}}, &oidc.Config{ClientID: "sample"})
	assertion := func(subject, email, kind string) string {
		signed, err := jwt.Signed(signer).Claims(jwt.Claims{Issuer: issuer, Subject: subject, Audience: jwt.Audience{"sample"}, Expiry: jwt.NewNumericDate(time.Now().Add(time.Minute))}).Claims(map[string]any{"email": email, "type": kind}).Serialize()
		if err != nil {
			t.Fatal(err)
		}
		return signed
	}
	const mailbox = "owner@example.test"
	auth := assertion("account", mailbox, "app")
	account := &fixtureAccount{}
	sends := 0
	var result error
	h := &controls{verifier: verifier, owner: fmt.Sprintf("%x", sha256.Sum256([]byte(mailbox))), domain: "keys.example.test", car: 1, account: account,
		send: func(ctx context.Context, token, action string, value int) error {
			sends++
			if token != "temporary-test" || action != "chargeLimit" || value != 80 {
				t.Fatal("incorrect command")
			}
			return result
		}}
	request := func(token, body string, status int, mutate ...string) reply {
		t.Helper()
		req := httptest.NewRequest("POST", path, strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Drive-Controls", "1")
		req.Header.Set("Cf-Access-Jwt-Assertion", token)
		if len(mutate) > 0 {
			switch mutate[0] {
			case "method":
				req.Method = "GET"
			case "query":
				req.URL.RawQuery = "target=1"
			default:
				req.Header.Set(mutate[0], "browser")
			}
		}
		res := httptest.NewRecorder()
		h.ServeHTTP(res, req)
		if res.Code != status || res.Header().Get("Cache-Control") != "private, no-store" || strings.Contains(res.Body.String(), "temporary-test") ||
			strings.Contains(res.Body.String(), mailbox) {
			t.Fatalf("status %d, expected %d", res.Code, status)
		}
		var r reply
		if res.Body.Len() > 0 {
			if err := json.Unmarshal(res.Body.Bytes(), &r); err != nil {
				t.Fatal(err)
			}
		}
		return r
	}
	const status = `{"op":"status","car":1}`
	const prepare = `{"op":"prepare","car":1,"action":"chargeLimit","value":80}`
	action := func(key string) string {
		return fmt.Sprintf(`{"op":"command","car":1,"action":"chargeLimit","value":80,"nonce":%q}`, key)
	}
	for _, denied := range []string{"", "invalid", assertion("account", "other@example.test", "app"), assertion("account", mailbox, "org"), assertion("", mailbox, "app")} {
		request(denied, prepare, 403)
	}
	for _, header := range []string{"Origin", "Sec-Fetch-Site", "Content-Type", "X-Drive-Controls"} {
		request(auth, prepare, 403, header)
	}
	request(auth, prepare, 404, "query")
	request(auth, prepare, 405, "method")
	for _, bad := range []string{`{"op":"status","car":2}`, `{"op":"command","car":1,"url":"other"}`, `{}`, prepare + "{}", prepare + strings.Repeat(" ", 8192)} {
		request(auth, bad, 400)
	}
	if request(auth, status, 200).Linked {
		t.Fatal("unexpected link")
	}
	request(auth, prepare, 409)
	request(auth, `{"op":"start","car":1}`, 200)
	request(auth, `{"op":"finish","car":1,"state":"fixture","code":"fixture"}`, 200)
	if r := request(auth, status, 200); !r.Linked || !r.RequiresPairing {
		t.Fatal("pairing instruction missing")
	}
	request(auth, `{"op":"prepare","car":1,"action":"wake","value":0}`, 409)
	request(auth, `{"op":"prepare","car":1,"action":"chargeLimit","value":101}`, 409)
	request(auth, action(""), 409)
	nonce := request(auth, prepare, 200).Nonce
	request(auth, strings.Replace(action(nonce), "80", "81", 1), 409)
	request(auth, action(nonce), 409)
	nonce = request(auth, prepare, 200).Nonce
	request(assertion("other", mailbox, "app"), action(nonce), 409)
	nonce = request(auth, prepare, 200).Nonce
	h.pending.expires = time.Now().Add(-time.Second)
	request(auth, action(nonce), 409)
	if sends != 0 || account.attempts != 0 {
		t.Fatal("accessed Tesla before explicit submission")
	}
	nonce = request(auth, prepare, 200).Nonce
	if r := request(auth, action(nonce), 200); r.RequiresPairing || !r.Linked {
		t.Fatal("pairing did not settle")
	}
	request(auth, action(nonce), 409)
	if sends != 1 || account.attempts != 1 {
		t.Fatal("replayed signed request")
	}
	h.mu.Lock()
	request(auth, prepare, 409)
	h.mu.Unlock()
	result = &commandError{code: "billing"}
	nonce = request(auth, prepare, 200).Nonce
	if request(auth, action(nonce), 402).Error != "billing" {
		t.Fatal("missing payment message")
	}
	result = &commandError{code: "rateLimited", retryAfter: 120}
	nonce = request(auth, prepare, 200).Nonce
	if request(auth, action(nonce), 429).RetryAfter != 120 {
		t.Fatal("reset not forwarded")
	}
	request(auth, prepare, 429)
	if request(auth, status, 200).RetryAfter < 118 {
		t.Fatal("cooldown missing")
	}
	if sends != 3 || account.attempts != 3 {
		t.Fatal("retried or polled after failure")
	}
	if request(auth, `{"op":"disconnect","car":1}`, 200).Linked {
		t.Fatal("still linked")
	}
}
