// Package mobile optionally accepts short-lived Drive owner credentials on one
// dedicated host. The normal Cloudflare Access handlers keep their own issuer.
package mobile

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

type ownerKey struct{}

// Authorized can only be set by the verifier after a successful signature check.
func Authorized(ctx context.Context) bool { return ctx.Value(ownerKey{}) == true }

var hostName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*(?:[.][a-z0-9][a-z0-9-]*)+[.][a-z]{2,63}$`)

func Configure(next http.Handler) http.Handler {
	h, err := protect(next, os.Getenv("DRIVE_MOBILE_HOST"), os.Getenv("DRIVE_LOGIN_HOST"), os.Getenv("DRIVE_LOGIN_PUBLIC_KEY"))
	if err != nil {
		log.Fatal("Invalid mobile access configuration")
	}
	return h
}
func protect(next http.Handler, host, issuer, key string) (http.Handler, error) {
	if host == "" && issuer == "" && key == "" {
		return next, nil
	}
	raw, e := base64.StdEncoding.Strict().DecodeString(key)
	if !hostName.MatchString(host) || !hostName.MatchString(issuer) || host == issuer || e != nil || len(raw) != ed25519.PublicKeySize || base64.StdEncoding.EncodeToString(raw) != key {
		return nil, errors.New("incomplete mobile identity")
	}
	public := ed25519.PublicKey(raw)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host {
			next.ServeHTTP(w, r)
			return
		}
		w.Header().Set("Cache-Control", "private, no-store")
		for _, header := range []string{"Cf-Access-Jwt-Assertion", "Cookie", "Origin", "Sec-Fetch-Site"} {
			if len(r.Header.Values(header)) != 0 {
				w.WriteHeader(http.StatusForbidden)
				return
			}
		}
		value, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || len(value) > 1400 || len(r.Header.Values("Authorization")) != 1 || !valid(value, public, issuer, host, time.Now()) {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		r.Header.Del("Authorization")
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), ownerKey{}, true)))
	}), nil
}
func valid(value string, key ed25519.PublicKey, issuer, host string, now time.Time) bool {
	token, e := jwt.ParseSigned(value, []jose.SignatureAlgorithm{jose.EdDSA})
	if e != nil {
		return false
	}
	var claims jwt.Claims
	if token.Claims(key, &claims) != nil || claims.Expiry == nil || claims.IssuedAt == nil || len(claims.Audience) != 1 {
		return false
	}
	issued, end := claims.IssuedAt.Time(), claims.Expiry.Time()
	return end.After(issued) && end.Sub(issued) <= 5*time.Minute && now.Before(end) && claims.ValidateWithLeeway(jwt.Expected{
		Issuer: "https://" + issuer, Subject: "drive-owner", AnyAudience: jwt.Audience{"https://" + host}, Time: now,
	}, 0) == nil
}
