package mobile

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

func TestOnlyOneAudienceOnTheMobileHost(t *testing.T) {
	const api, issuer = "drive.example.org", "login.example.org"
	pub, key, _ := ed25519.GenerateKey(rand.Reader)
	_, other, _ := ed25519.GenerateKey(rand.Reader)
	next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !Authorized(r.Context()) {
			w.WriteHeader(418)
			return
		}
		if r.Header.Get("Authorization") != "" {
			t.Fatal("forwarded bearer")
		}
		w.WriteHeader(204)
	})
	encoded := base64.StdEncoding.EncodeToString(pub)
	for _, bad := range [][3]string{{"", issuer, encoded}, {api, issuer, ""}, {api, "other/path", encoded}, {api, api, encoded}, {api, issuer, "garbage"}} {
		if _, e := protect(next, bad[0], bad[1], bad[2]); e == nil {
			t.Fatal("accepted partial mobile settings")
		}
	}
	h, e := protect(next, api, issuer, encoded)
	if e != nil {
		t.Fatal(e)
	}
	now := time.Now()
	signed := func(key ed25519.PrivateKey, edit func(*jwt.Claims)) string {
		s, e := jose.NewSigner(jose.SigningKey{Algorithm: jose.EdDSA, Key: key}, nil)
		if e != nil {
			t.Fatal(e)
		}
		c := jwt.Claims{Issuer: "https://" + issuer, Subject: "drive-owner", Audience: jwt.Audience{"https://" + api}, IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(5 * time.Minute))}
		if edit != nil {
			edit(&c)
		}
		token, e := jwt.Signed(s).Claims(c).Serialize()
		if e != nil {
			t.Fatal(e)
		}
		return "Bearer " + token
	}
	call := func(host, value, duplicate string, want int) {
		t.Helper()
		r := httptest.NewRequest("GET", "https://"+host+"/mobile/v1/snapshot", nil)
		r.Header.Set("Authorization", value)
		if duplicate != "" {
			r.Header.Add(duplicate, "")
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want || w.Body.Len() != 0 {
			t.Fatalf("status %d wanted %d", w.Code, want)
		}
	}
	good := signed(key, nil)
	call(api, good, "", 204)
	call("else.example.org", good, "", 418)
	call(api, signed(other, nil), "", 401)
	call(api, good, "Authorization", 401)
	for _, k := range []string{"Cookie", "Cf-Access-Jwt-Assertion", "Origin", "Sec-Fetch-Site"} {
		call(api, good, k, 403)
	}
	for _, v := range []string{"", "Bearer ", "Basic test", good + "."} {
		call(api, v, "", 401)
	}
	for _, edit := range []func(*jwt.Claims){
		func(c *jwt.Claims) { c.Issuer = "https://other.example.org" },
		func(c *jwt.Claims) { c.Subject = "viewer" },
		func(c *jwt.Claims) { c.Audience = jwt.Audience{"other"} },
		func(c *jwt.Claims) { c.Audience = append(c.Audience, "other") },
		func(c *jwt.Claims) { c.Expiry = nil }, func(c *jwt.Claims) { c.IssuedAt = nil },
		func(c *jwt.Claims) { c.Expiry = jwt.NewNumericDate(now.Add(301 * time.Second)) },
		func(c *jwt.Claims) {
			c.IssuedAt = jwt.NewNumericDate(now.Add(-2 * time.Minute))
			c.Expiry = jwt.NewNumericDate(now.Add(-time.Minute))
		},
		func(c *jwt.Claims) { c.IssuedAt = jwt.NewNumericDate(now.Add(time.Minute)) },
	} {
		call(api, signed(key, edit), "", 401)
	}
}
