package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	authorizeURL  = "https://auth.tesla.com/oauth2/v3/authorize"
	tokenURL      = "https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token"
	fleetAudience = "https://fleet-api.prd.na.vn.cloud.tesla.com"
	fleetScopes   = "openid offline_access vehicle_cmds vehicle_charging_cmds"
)

var fleetCallback = regexp.MustCompile("^https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}/oauth/tesla/callback$")

type fleetLink struct {
	Owner   string `json:"owner"`
	Refresh string `json:"refresh"`
}

// The command handler serializes linking, refresh, dispatch and disconnection.
type fleetAuth struct {
	clientID, secret, redirect, path string
	target                           string
	transport                        http.RoundTripper
	pending, pendingOwner            string
	deadline                         time.Time
	link                             fleetLink
	token                            string
	expires                          time.Time
}

func validCredential(s string) bool {
	if len(s) == 0 || len(s) > 16384 {
		return false
	}
	for i := range len(s) {
		if s[i] < 33 || s[i] > 126 {
			return false
		}
	}
	return true
}

func newFleetAuth(clientID, secret, redirectURI, tokenPath, vin string, car int, approvalID string) (*fleetAuth, error) {
	failure := &commandError{code: "unavailable"}
	if !validCredential(approvalID) || !validCredential(clientID) || !validCredential(secret) || !fleetCallback.MatchString(redirectURI) ||
		len(redirectURI) > 253+len("https:///oauth/tesla/callback") || !filepath.IsAbs(tokenPath) {
		return nil, failure
	}
	dir, err := os.Lstat(filepath.Dir(tokenPath))
	if err != nil || !dir.IsDir() || dir.Mode().Perm() != 0700 {
		return nil, failure
	}
	a := &fleetAuth{clientID: clientID, secret: secret, redirect: redirectURI, path: tokenPath,
		// An enrolled phone change must never inherit a prior Tesla authorization.
		target: vin + "\x00" + strconv.Itoa(car) + "\x00" + approvalID, transport: http.DefaultTransport}
	info, err := os.Lstat(tokenPath)
	if os.IsNotExist(err) {
		return a, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 || info.Size() > 64<<10 {
		return nil, failure
	}
	data, err := os.ReadFile(tokenPath)
	if err != nil || json.Unmarshal(data, &a.link) != nil || !validCredential(a.link.Owner) || !validCredential(a.link.Refresh) {
		return nil, failure
	}
	return a, nil
}

func (a *fleetAuth) owner(subject string) string {
	hash := sha256.Sum256([]byte(a.clientID + "\x00" + a.redirect + "\x00" + a.target + "\x00" + subject))
	return base64.RawURLEncoding.EncodeToString(hash[:])
}

func (a *fleetAuth) linked(subject string) bool {
	return subject != "" && a.link.Owner == a.owner(subject)
}

func (a *fleetAuth) start(subject string) (string, error) {
	if subject == "" || a.link.Owner != "" {
		return "", &commandError{code: "rejected"}
	}
	var random [32]byte
	rand.Read(random[:])
	a.pending = base64.RawURLEncoding.EncodeToString(random[:])
	a.pendingOwner = a.owner(subject)
	a.deadline = time.Now().Add(10 * time.Minute)
	query := url.Values{
		"client_id": {a.clientID}, "response_type": {"code"}, "redirect_uri": {a.redirect},
		"scope": {fleetScopes}, "state": {a.pending},
		"require_requested_scopes": {"true"}, "prompt_missing_scopes": {"true"}, "show_keypair_step": {"true"},
	}
	return authorizeURL + "?" + query.Encode(), nil
}

func (a *fleetAuth) finish(ctx context.Context, subject, state, code string) error {
	if subject == "" || a.link.Owner != "" || a.pendingOwner != a.owner(subject) || !time.Now().Before(a.deadline) ||
		subtle.ConstantTimeCompare([]byte(state), []byte(a.pending)) != 1 {
		return &commandError{code: "rejected"}
	}
	// Consume the state before attempting the one-time exchange, even on a timeout.
	a.pending, a.pendingOwner = "", ""
	if !validCredential(code) {
		return &commandError{code: "rejected"}
	}
	return a.exchange(ctx, subject, url.Values{
		"grant_type": {"authorization_code"}, "code": {code}, "client_secret": {a.secret},
		"audience": {fleetAudience}, "redirect_uri": {a.redirect}, "scope": {fleetScopes},
	})
}

func (a *fleetAuth) access(ctx context.Context, subject string) (string, error) {
	if !a.linked(subject) || a.link.Refresh == "" {
		return "", &commandError{code: "signIn"}
	}
	if !time.Now().Before(a.expires) {
		err := a.exchange(ctx, subject, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {a.link.Refresh}})
		if err != nil {
			return "", err
		}
	}
	return a.token, nil
}

// While the directory change is uncertain, allow the owner to disconnect
// again but keep every credential out of use.
func (a *fleetAuth) syncDirectory(owner string) error {
	a.link, a.token, a.expires = fleetLink{Owner: owner}, "", time.Time{}
	dir, err := os.Open(filepath.Dir(a.path))
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func (a *fleetAuth) disconnect(subject string) error {
	if subject == "" || (a.link.Owner != "" && !a.linked(subject)) {
		return &commandError{code: "rejected"}
	}
	if a.linked(subject) {
		if err := os.Remove(a.path); err != nil && !os.IsNotExist(err) {
			return &commandError{code: "unavailable"}
		}
		if a.syncDirectory(a.link.Owner) != nil {
			return &commandError{code: "unavailable"}
		}
		a.link = fleetLink{}
	}
	if a.pendingOwner == a.owner(subject) {
		a.pending, a.pendingOwner = "", ""
	}
	return nil
}

func (a *fleetAuth) exchange(ctx context.Context, subject string, form url.Values) error {
	failure := &commandError{code: "unavailable"}
	form.Set("client_id", a.clientID)
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return failure
	}
	req.GetBody = nil
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	res, err := a.transport.RoundTrip(req)
	if err != nil {
		return failure
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusBadRequest {
		return &commandError{code: "signIn"}
	}
	if e := responseError(res.StatusCode, res.Header); e != nil {
		return e
	}
	var tok struct {
		Access  string          `json:"access_token"`
		Refresh string          `json:"refresh_token"`
		Type    string          `json:"token_type"`
		Seconds int64           `json:"expires_in"`
		Scope   json.RawMessage `json:"scope"`
	}
	const maxBytes = 64 << 10
	body, err := io.ReadAll(io.LimitReader(res.Body, maxBytes+1))
	if err != nil || len(body) > maxBytes || json.Unmarshal(body, &tok) != nil ||
		!validCredential(tok.Access) || !validCredential(tok.Refresh) || tok.Seconds <= 30 || tok.Seconds > 90*86400 ||
		(tok.Type != "" && !strings.EqualFold(tok.Type, "Bearer")) {
		return failure
	}
	if tok.Scope != nil {
		var scope string
		if json.Unmarshal(tok.Scope, &scope) != nil {
			return failure
		}
		granted := strings.Fields(scope)
		if !slices.Contains(granted, "vehicle_cmds") || !slices.Contains(granted, "vehicle_charging_cmds") {
			return &commandError{code: "signIn"}
		}
	}
	next := fleetLink{Owner: a.owner(subject), Refresh: tok.Refresh}
	// Persist the rotated refresh token before making the access token available for commands.
	f, err := os.CreateTemp(filepath.Dir(a.path), ".link-")
	if err != nil {
		return failure
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(next)
	if err == nil {
		err = f.Sync()
	}
	if f.Close() != nil || err != nil || os.Rename(f.Name(), a.path) != nil {
		return failure
	}
	if a.syncDirectory(next.Owner) != nil {
		return failure
	}
	a.link, a.token = next, tok.Access
	a.expires = time.Now().Add(time.Duration(tok.Seconds-30) * time.Second)
	return nil
}
