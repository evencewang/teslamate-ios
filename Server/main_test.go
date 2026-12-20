package main

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"errors"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

func TestReadBoundary(t *testing.T) {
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
	token := func(iss, audience string, ttl time.Duration) string {
		s, err := jwt.Signed(signer).Claims(jwt.Claims{
			Issuer: iss, Subject: "test", Audience: jwt.Audience{audience}, Expiry: jwt.NewNumericDate(time.Now().Add(ttl)),
		}).Serialize()
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	valid := token(issuer, "drive", time.Minute)
	for _, tc := range []struct {
		method, target, assertion string
		want                      int
	}{
		{"GET", path, "", 401},
		{"GET", path, "invalid", 401},
		{"GET", path, token(issuer, "other", time.Minute), 401},
		{"GET", path, token(issuer, "drive", -time.Minute), 401},
		{"GET", path, token("https://other.example", "drive", time.Minute), 401},
		{"GET", path + "?vehicle=2", valid, 404},
		{"GET", path + "/", valid, 404},
		{"HEAD", path, valid, 405},
		{"POST", path, valid, 405},
		{"PATCH", path, valid, 405},
		{"GET", path, valid, 200},
	} {
		called := false
		h := endpoint(verifier, func(ctx context.Context) ([]byte, error) {
			called = true
			return []byte("{}"), nil
		}, nil, nil, nil)
		req := httptest.NewRequest(tc.method, tc.target, nil)
		req.Header.Set("Cf-Access-Jwt-Assertion", tc.assertion)
		res := httptest.NewRecorder()
		h(res, req)
		if res.Code != tc.want || called != (tc.want == 200) || res.Header().Get("Cache-Control") != "private, no-store" {
			t.Errorf("%s %s: wanted %d, got %d, read=%t", tc.method, tc.target, tc.want, res.Code, called)
		}
	}
	res := httptest.NewRecorder()
	req := httptest.NewRequest("GET", path, nil)
	req.Header.Set("Cf-Access-Jwt-Assertion", valid)
	endpoint(verifier, func(context.Context) ([]byte, error) {
		return nil, errors.New("private diagnostic")
	}, nil, nil, nil)(res, req)
	if res.Code != 503 || res.Body.Len() != 0 {
		t.Error("Database errors must remain private")
	}
}
