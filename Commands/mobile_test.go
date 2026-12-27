package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/evencewang/teslamate-ios/Mobile"
	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

func TestMobileControlsStillRequirePhoneApproval(t *testing.T) {
	const api, issuer = "mobile.example.test", "login.example.test"
	public, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("DRIVE_MOBILE_HOST", api)
	t.Setenv("DRIVE_LOGIN_HOST", issuer)
	t.Setenv("DRIVE_LOGIN_PUBLIC_KEY", base64.StdEncoding.EncodeToString(public))
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.EdDSA, Key: key}, nil)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	token, err := jwt.Signed(signer).Claims(jwt.Claims{
		Issuer: "https://" + issuer, Subject: "drive-owner", Audience: jwt.Audience{"https://" + api},
		IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(time.Minute)),
	}).Serialize()
	if err != nil {
		t.Fatal(err)
	}
	auth := "Bearer " + token
	account := &fixtureAccount{active: true}
	s := &controls{account: account, mobileSubject: "11111111-2222-3333-4444-555555555555",
		send: func(context.Context, string, string, int) error {
			t.Fatal("dispatched without phone approval")
			return nil
		}}
	testPhone(t, s)
	h := mobile.Configure(s)
	post := func(host, value, extra, body string, want int) reply {
		t.Helper()
		r := httptest.NewRequest("POST", path, strings.NewReader(body))
		r.Host = host
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("X-Drive-Controls", "1")
		if value != "" {
			r.Header.Set("Authorization", value)
		}
		if extra != "" {
			r.Header.Add(extra, "fixture")
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want || w.Header().Get("Cache-Control") != "private, no-store" ||
			(want == 401 || want == 403) && w.Body.Len() != 0 {
			t.Fatalf("%s: wanted %d, got %d with %d bytes", host, want, w.Code, w.Body.Len())
		}
		var result reply
		if w.Body.Len() != 0 && json.Unmarshal(w.Body.Bytes(), &result) != nil {
			t.Fatal("invalid controls reply")
		}
		return result
	}
	const status = `{"op":"status","car":1}`
	post(api, "", "", status, 401)
	post(api, auth+".", "", status, 401)
	post(api, auth, "Authorization", status, 401)
	post(api, auth, "Cf-Access-Jwt-Assertion", status, 403)
	post(api, auth, "Cookie", status, 403)
	post(s.host, auth, "", status, 403)
	if got := post(api, auth, "", status, 200); !got.Linked || got.KeyID != s.key.id || got.Domain != s.domain {
		t.Fatal("mobile owner did not see the enrolled phone and linked account")
	}
	ticket := post(api, auth, "", `{"op":"challenge","purpose":"command","car":1,"action":"lock","value":0}`, 200)
	if ticket.Nonce == "" || s.pending.subject != s.mobileSubject {
		t.Fatal("challenge was not bound to the configured owner")
	}
	unsigned := `{"op":"command","car":1,"action":"lock","value":0,"nonce":"` + ticket.Nonce + `"}`
	if result := post(api, auth, "", unsigned, 409); result.Error != "rejected" {
		t.Fatal("unsigned command was not rejected")
	}
	s.mobileSubject = ""
	post(api, auth, "", status, 403)
	if account.attempts != 0 || account.changes != 0 {
		t.Fatal("mobile authentication alone accessed or changed the Tesla account")
	}
}
