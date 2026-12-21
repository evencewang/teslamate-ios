package main

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"errors"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

func accessAssertions(t *testing.T) (*oidc.IDTokenVerifier, func(string, string) string) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, nil)
	if err != nil {
		t.Fatal(err)
	}
	const issuer = "https://example.cloudflareaccess.com"
	verifier := oidc.NewVerifier(issuer, &oidc.StaticKeySet{PublicKeys: []crypto.PublicKey{key.Public()}}, &oidc.Config{ClientID: "drive"})
	token := func(mail, kind string) string {
		s, err := jwt.Signed(signer).Claims(jwt.Claims{Issuer: issuer, Subject: "fixture", Audience: jwt.Audience{"drive"},
			Expiry: jwt.NewNumericDate(time.Now().Add(time.Minute))}).Claims(map[string]any{"email": mail, "type": kind}).Serialize()
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	return verifier, token
}

func TestCostBoundary(t *testing.T) {
	verifier, token := accessAssertions(t)
	const mailbox = "owner@example.test"
	owner := token("Owner@example.test", "app")
	other := token("someone@example.test", "app")
	const body = `{"chargeID":7,"startMicros":1704067200123456,"previousCents":null,"totalCents":1099}`
	saves := 0
	editor := &costEditor{fmt.Sprintf("%x", sha256.Sum256([]byte(mailbox))), func(_ context.Context, id int32, start int64, prev *int64, cents int32) (bool, error) {
		saves++
		if id != 7 || start != 1704067200123456 {
			t.Fatal("wrong session")
		}
		if prev != nil {
			return false, nil
		}
		if cents == 0 {
			return false, errors.New("private diagnostics")
		}
		if cents != 1099 {
			t.Fatal("wrong price")
		}
		return true, nil
	}}
	h := endpoint(verifier, func(context.Context) ([]byte, error) { return []byte("{}"), nil }, editor, nil, nil)
	for _, tc := range []struct {
		token, body, header string
		code                int
		saved               bool
	}{
		{"", body, "", 401, false},
		{other, body, "", 403, false},
		{token(mailbox, "org"), body, "", 403, false},
		{owner, body, "Origin", 403, false},
		{owner, body, "Sec-Fetch-Site", 403, false},
		{owner, body, "Content-Type", 403, false},
		{owner, body, "X-Drive-Cost", 403, false},
		{owner, body + "{}", "", 400, false},
		{owner, body + strings.Repeat(" ", 600), "", 400, false},
		{owner, strings.Replace(body, "1099", "-1", 1), "", 400, false},
		{owner, strings.Replace(body, "1099", "1000000", 1), "", 400, false},
		{owner, strings.Replace(body, "1099", "5.3", 1), "", 400, false},
		{owner, strings.Replace(body, "1099", "null", 1), "", 400, false},
		{owner, strings.Replace(body, "1099", `123,"totalCents":1099`, 1), "", 400, false},
		{owner, strings.Replace(body, "1099", `123,"TOTALCENTS":1099`, 1), "", 400, false},
		{owner, strings.Replace(body, "chargeID", "ChargeID", 1), "", 400, false},
		{owner, strings.Replace(body, "null", `123,"previousCents":null`, 1), "", 400, false},
		{owner, strings.Replace(body, `"totalCents":1099`, `"energy":5`, 1), "", 400, false},
		{owner, strings.Replace(body, `"previousCents":null,`, "", 1), "", 400, false},
		{owner, strings.Replace(body, "null", "0", 1), "", 409, true},
		{owner, strings.Replace(body, "1099", "0", 1), "", 503, true},
		{owner, body, "", 204, true},
	} {
		before := saves
		req := httptest.NewRequest("PATCH", path, strings.NewReader(tc.body))
		req.Header.Set("Cf-Access-Jwt-Assertion", tc.token)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Drive-Cost", "CAD")
		if tc.header != "" {
			req.Header.Set(tc.header, "unexpected")
		}
		res := httptest.NewRecorder()
		h(res, req)
		if res.Code != tc.code || res.Body.Len() != 0 || (saves != before) != tc.saved || res.Header().Get("Cache-Control") != "private, no-store" {
			t.Errorf("wanted %d, got %d with %d calls", tc.code, res.Code, saves-before)
		}
	}
	for _, name := range []string{"Cf-Access-Jwt-Assertion", "Content-Type", "X-Drive-Cost", "Origin", "Sec-Fetch-Site"} {
		before := saves
		req := httptest.NewRequest("PATCH", path, strings.NewReader(body))
		req.Header.Set("Cf-Access-Jwt-Assertion", owner)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Drive-Cost", "CAD")
		req.Header.Add(name, "")
		res := httptest.NewRecorder()
		h(res, req)
		if res.Code != 403 || res.Body.Len() != 0 || saves != before {
			t.Errorf("accepted ambiguous %s header", name)
		}
	}
	for auth, want := range map[string]string{owner: "CAD", other: ""} {
		req := httptest.NewRequest("GET", path, nil)
		req.Header.Set("Cf-Access-Jwt-Assertion", auth)
		res := httptest.NewRecorder()
		h(res, req)
		if res.Code != 200 || res.Header().Get("X-Drive-Cost") != want {
			t.Error("unexpected editing permission")
		}
	}
}
