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
	changes  int
	delay    bool
}

func (f *fixtureAccount) owner(subject string) string { return "test-owner/" + subject }
func (f *fixtureAccount) linked(string) bool          { return f.active }
func (f *fixtureAccount) start(string) (string, error) {
	f.changes++
	return "https://auth.tesla.com/oauth2/v3/authorize", nil
}
func (f *fixtureAccount) finish(context.Context, string, string, string) error {
	f.changes++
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
func (f *fixtureAccount) disconnect(string) error { f.changes++; f.active = false; return nil }

func TestExpiryDuringRefreshStopsDispatch(t *testing.T) {
	account := &fixtureAccount{active: true, delay: true}
	s := controls{account: account, send: func(context.Context, string, string, int) error {
		t.Fatal("dispatched expired command")
		return nil
	}}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	key := testPhone(t, &s)
	r := request{Operation: "command", Car: 1, Action: "lock", Value: new(int)}
	s.pending = intent{subject: "test", nonce: "sample", operation: "command", action: "lock", expires: time.Now().Add(100 * time.Millisecond)}
	_, err := s.run(ctx, "test", signTest(t, &s, key, r))
	checkOAuthError(t, err, "expired")
	if account.attempts != 1 || ctx.Err() != nil {
		t.Fatal("refresh did not use the confirmation deadline")
	}
}

func TestWakeRequiresItsOwnApprovalAndDoesNotConfirmPairingOrStartClimate(t *testing.T) {
	account := &fixtureAccount{active: true}
	var calls []string
	var sendErr error
	s := &controls{account: account, send: func(_ context.Context, token, action string, value int) error {
		if token != "temporary-test" || value != 0 {
			t.Fatal("unexpected arguments")
		}
		calls = append(calls, action)
		return sendErr
	}}
	key := testPhone(t, s)
	ctx := context.Background()
	status := request{Operation: "status", Car: 1}
	challenge := request{Operation: "challenge", Purpose: "command", Car: 1, Action: "wake", Value: new(int)}
	command := request{Operation: "command", Car: 1, Action: "wake", Value: new(int)}
	approve := func(action string) request {
		t.Helper()
		q, r := challenge, command
		q.Action, r.Action = action, action
		if _, err := s.run(ctx, "owner", q); err != nil {
			t.Fatal(err)
		}
		return signTest(t, s, key, r)
	}
	if r, err := s.run(ctx, "owner", status); err != nil || !r.WakeSupported || !r.RequiresPairing {
		t.Fatal("wake availability or pairing state missing")
	}
	bad := approve("climateOn")
	bad.Action = "wake"
	other := testPhone(t, &controls{})
	for _, r := range []request{command, bad} {
		if _, err := s.run(ctx, "owner", r); err == nil {
			t.Fatal("accepted an unapproved wake")
		}
	}
	if _, err := s.run(ctx, "owner", challenge); err != nil {
		t.Fatal(err)
	}
	if _, err := s.run(ctx, "owner", signTest(t, s, other, command)); err == nil {
		t.Fatal("accepted a different phone's signature")
	}
	approved := approve("wake")
	if len(calls) != 0 || account.attempts != 0 {
		t.Fatal("accessed Tesla before signed wake")
	}
	res, err := s.run(ctx, "owner", approved)
	if err != nil || !res.Linked || !res.RequiresPairing || !res.WakeSupported || res.WakeRetryAfter < 59 ||
		account.attempts != 1 || strings.Join(calls, ",") != "wake" {
		t.Fatal("wake must neither confirm a key nor start climate")
	}
	for _, r := range []request{challenge, approved} {
		if _, err := s.run(ctx, "owner", r); err == nil || err.Error() != "wakePending" {
			t.Fatal("duplicate wake was not blocked")
		}
	}
	if res, err := s.run(ctx, "owner", status); err != nil || res.WakeRetryAfter < 59 || len(calls) != 1 || account.attempts != 1 {
		t.Fatal("local status lost the wake cooldown or contacted Tesla")
	}
	if res, err := s.run(ctx, "owner", approve("climateOn")); err != nil || res.RequiresPairing ||
		strings.Join(calls, ",") != "wake,climateOn" || account.attempts != 2 {
		t.Fatal("a separately approved climate command was blocked")
	}
	s.wakeAfter = time.Time{}
	if _, err := s.run(ctx, "owner", approved); err == nil || len(calls) != 2 {
		t.Fatal("replayed a consumed wake approval")
	}
	if res, err := s.run(ctx, "owner", approve("wake")); err != nil || res.RequiresPairing {
		t.Fatal("wake lost existing pairing evidence")
	}
	s.wakeAfter = time.Time{}
	sendErr = &commandError{code: "billing"}
	if _, err := s.run(ctx, "owner", approve("wake")); err != sendErr || !s.wakeAfter.IsZero() {
		t.Fatal("a payment refusal cannot be treated as an accepted wake")
	}
	sendErr = &commandError{code: "unconfirmed"}
	if _, err := s.run(ctx, "owner", approve("wake")); err != sendErr {
		t.Fatal("unknown wake outcome was lost")
	}
	if _, err := s.run(ctx, "owner", challenge); err == nil || err.Error() != "wakePending" || len(calls) != 5 {
		t.Fatal("ambiguous wake was retried")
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
	post := func(token, body string, status int, mutate ...string) reply {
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
			case "duplicate":
				req.Header.Add(mutate[1], req.Header.Get(mutate[1]))
			case "empty":
				req.Header.Set(mutate[1], "")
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
		if res.Body.Len() > 0 && (r.KeyID != h.key.id || r.Domain != h.domain) {
			t.Fatal("missing command service identity")
		}
		return r
	}
	const status = `{"op":"status","car":1}`
	const prepare = `{"op":"challenge","purpose":"command","car":1,"action":"chargeLimit","value":80}`
	private := testPhone(t, h)
	jsonBody := func(r request) string {
		b, err := json.Marshal(r)
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	signed := func(r request) string {
		challenge := request{Operation: "challenge", Purpose: r.Operation, Action: r.Action, Value: r.Value, Car: r.Car}
		res := post(auth, jsonBody(challenge), 200)
		if res.Nonce == "" || res.Nonce != h.pending.nonce || res.Expires != h.pending.expires.Unix() {
			t.Fatal("bad challenge")
		}
		return jsonBody(signTest(t, h, private, r))
	}
	charge := request{Operation: "command", Car: 1, Action: "chargeLimit", Value: new(80)}
	for _, denied := range []string{"", "invalid", assertion("account", "other@example.test", "app"), assertion("account", mailbox, "org"), assertion("", mailbox, "app")} {
		post(denied, prepare, 403)
	}
	for _, header := range []string{"Origin", "Sec-Fetch-Site", "Content-Type", "X-Drive-Controls"} {
		post(auth, prepare, 403, header)
	}
	for _, header := range []string{"Origin", "Sec-Fetch-Site"} {
		post(auth, prepare, 403, "empty", header)
	}
	for _, header := range []string{"Cf-Access-Jwt-Assertion", "Content-Type", "X-Drive-Controls"} {
		post(auth, prepare, 403, "duplicate", header)
	}
	post(auth, prepare, 404, "query")
	post(auth, prepare, 405, "method")
	for _, bad := range []string{`{"op":"status","car":2}`, `{"op":"command","car":1,"url":"other"}`,
		`{"op":"command","op":"status","car":1}`, `{"op":"status","Car":1}`, `{"op":"status","car":1,"value":null}`,
		`{"op":"status","car":1,"action":"lock"}`, `{}`, prepare + "{}", prepare + strings.Repeat(" ", 8192)} {
		post(auth, bad, 400)
	}
	if post(auth, status, 200).Linked {
		t.Fatal("unexpected link")
	}
	post(auth, prepare, 409)
	start := request{Operation: "start", Car: 1}
	finish := request{Operation: "finish", Car: 1, State: strings.Repeat("a", 43), Code: "fixture"}
	post(auth, jsonBody(start), 409)
	post(auth, jsonBody(finish), 409)
	post(auth, signed(start), 200)
	post(auth, signed(finish), 200)
	if r := post(auth, status, 200); !r.Linked || !r.RequiresPairing {
		t.Fatal("pairing instruction missing")
	}
	post(auth, strings.Replace(prepare, "chargeLimit", "wake", 1), 409)
	post(auth, strings.Replace(prepare, "80", "101", 1), 409)
	post(auth, strings.Replace(prepare, `"challenge","purpose":"command"`, `"prepare"`, 1), 409)
	post(auth, jsonBody(charge), 409)
	unsigned := charge
	unsigned.Nonce = post(auth, prepare, 200).Nonce
	post(auth, jsonBody(unsigned), 409)
	valid := signed(charge)
	post(auth, strings.Replace(valid, `"value":80`, `"value":81`, 1), 409)
	post(auth, valid, 409)
	post(assertion("other", mailbox, "app"), signed(charge), 409)
	valid = signed(charge)
	h.pending.expires = time.Now().Add(-time.Second)
	post(auth, valid, 409)
	if sends != 0 || account.attempts != 0 {
		t.Fatal("accessed Tesla before explicit submission")
	}
	valid = signed(charge)
	if r := post(auth, valid, 200); r.RequiresPairing || !r.Linked {
		t.Fatal("pairing did not settle")
	}
	post(auth, valid, 409)
	if sends != 1 || account.attempts != 1 {
		t.Fatal("replayed signed request")
	}
	h.mu.Lock()
	post(auth, prepare, 409)
	h.mu.Unlock()
	result = &commandError{code: "billing"}
	if post(auth, signed(charge), 402).Error != "billing" {
		t.Fatal("missing payment message")
	}
	result = &commandError{code: "rateLimited", retryAfter: 120}
	if post(auth, signed(charge), 429).RetryAfter != 120 {
		t.Fatal("reset not forwarded")
	}
	post(auth, prepare, 429)
	if post(auth, status, 200).RetryAfter < 118 {
		t.Fatal("cooldown missing")
	}
	if sends != 3 || account.attempts != 3 {
		t.Fatal("retried or polled after failure")
	}
	disconnect := request{Operation: "disconnect", Car: 1}
	post(auth, jsonBody(disconnect), 409)
	if post(auth, signed(disconnect), 200).Linked {
		t.Fatal("still linked")
	}
}
