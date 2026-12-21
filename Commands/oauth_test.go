package main

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

const (
	testCallback = "https://fleet.example.org/oauth/tesla/callback"
	testSubject  = "owner-subject"
	testTokens   = `{"access_token":"access-one","refresh_token":"refresh-one","token_type":"Bearer","expires_in":3600,"scope":"vehicle_charging_cmds openid vehicle_cmds offline_access"}`
)

type tokenTransport func(*http.Request) (*http.Response, error)

func (f tokenTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func testAuth(t *testing.T, path string) *fleetAuth {
	t.Helper()
	if path == "" {
		dir := t.TempDir()
		if err := os.Chmod(dir, 0700); err != nil {
			t.Fatal(err)
		}
		path = filepath.Join(dir, "token.json")
	}
	a, err := newFleetAuth("client", "client-secret", testCallback, path, "synthetic", 1, "fixture-phone")
	if err != nil {
		t.Fatal(err)
	}
	a.transport = tokenTransport(func(*http.Request) (*http.Response, error) {
		t.Fatal("unexpected network call")
		return nil, nil
	})
	return a
}

func loginState(t *testing.T, a *fleetAuth) string {
	t.Helper()
	raw, err := a.start(testSubject)
	if err != nil {
		t.Fatal(err)
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.Host != "auth.tesla.com" || u.Path != "/oauth2/v3/authorize" {
		t.Fatal("unexpected authorize endpoint")
	}
	q := u.Query()
	if q.Get("client_id") != "client" || q.Get("redirect_uri") != testCallback || q.Get("response_type") != "code" ||
		q.Get("scope") != "openid offline_access vehicle_cmds vehicle_charging_cmds" ||
		q.Get("require_requested_scopes") != "true" || len(q.Get("state")) != 43 ||
		strings.Contains(raw, "client-secret") || strings.Contains(raw, testSubject) {
		t.Fatal("wrong grant, state or scope")
	}
	return q.Get("state")
}

func checkOAuthError(t *testing.T, err error, want string) {
	t.Helper()
	var e *commandError
	if !errors.As(err, &e) || e.code != want || err.Error() != want {
		t.Fatal("expected only", want)
	}
}

func TestOAuthOwnerStateAndReplay(t *testing.T) {
	ctx := context.Background()
	a := testAuth(t, "")
	if _, err := a.start(""); err == nil {
		t.Fatal("anonymous link")
	}
	first := loginState(t, a)
	state := loginState(t, a)
	if first == state {
		t.Fatal("state reused")
	}
	checkOAuthError(t, a.finish(ctx, testSubject, first, "code"), "rejected")
	checkOAuthError(t, a.finish(ctx, "other", state, "code"), "rejected")
	a.deadline = time.Now().Add(-time.Second)
	checkOAuthError(t, a.finish(ctx, testSubject, state, "code"), "rejected")
	state = loginState(t, a)
	checkOAuthError(t, a.finish(ctx, testSubject, state, "x\ninvalid"), "rejected")
	checkOAuthError(t, a.finish(ctx, testSubject, state, "code"), "rejected")
	state = loginState(t, a)
	if err := a.disconnect(testSubject); err != nil {
		t.Fatal(err)
	}
	checkOAuthError(t, a.finish(ctx, testSubject, state, "code"), "rejected")
}

func TestOAuthOnlyRefreshesForCommandsAndRotatesOnDisk(t *testing.T) {
	ctx := context.Background()
	a := testAuth(t, "")
	state := loginState(t, a)
	calls := 0
	fake := tokenTransport(func(req *http.Request) (*http.Response, error) {
		calls++
		if req.Method != "POST" || req.URL.String() != "https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token" ||
			req.GetBody != nil || req.Header.Get("Content-Type") != "application/x-www-form-urlencoded" {
			t.Fatal("unexpected token request")
		}
		if req.ParseForm() != nil {
			t.Fatal("could not parse grant")
		}
		want := url.Values{
			"client_id": {"client"}, "grant_type": {"authorization_code"}, "code": {"code+/="},
			"client_secret": {"client-secret"}, "redirect_uri": {testCallback},
			"audience": {"https://fleet-api.prd.na.vn.cloud.tesla.com"}, "scope": {fleetScopes},
		}
		body := testTokens
		if calls > 1 {
			want = url.Values{"client_id": {"client"}, "grant_type": {"refresh_token"}, "refresh_token": {"refresh-one"}}
			body = `{"access_token":"access-two","refresh_token":"refresh-two","expires_in":3000}`
		}
		if !reflect.DeepEqual(want, req.PostForm) {
			t.Fatal("unexpected grant fields")
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
	})
	a.transport = fake
	if err := a.finish(ctx, testSubject, state, "code+/="); err != nil {
		t.Fatal(err)
	}
	if !a.linked(testSubject) || a.linked("other") || calls != 1 {
		t.Fatal("owner is not bound")
	}
	checkOAuthError(t, a.finish(ctx, testSubject, state, "code"), "rejected")
	if _, err := a.start(testSubject); err == nil {
		t.Fatal("overwriting a link")
	}
	checkOAuthError(t, a.disconnect("other"), "rejected")
	otherPhone, err := newFleetAuth("client", "client-secret", testCallback, a.path, "synthetic", 1, "replacement")
	if err != nil || otherPhone.linked(testSubject) {
		t.Fatal("a new approval key inherited a previous grant")
	}
	if _, err := otherPhone.access(ctx, testSubject); err == nil {
		t.Fatal("a different phone could use the previous token")
	}
	for _, target := range []struct {
		vin string
		car int
	}{{"synthetic", 2}, {"changed", 1}} {
		changed, err := newFleetAuth("client", "client-secret", testCallback, a.path, target.vin, target.car, "fixture-phone")
		if err != nil || changed.linked(testSubject) {
			t.Fatal("unexpected authorization after changing vehicle")
		}
		_, err = changed.access(ctx, testSubject)
		checkOAuthError(t, err, "signIn")
	}
	if token, err := a.access(ctx, testSubject); err != nil || token != "access-one" || calls != 1 {
		t.Fatal("cache ignored")
	}
	a = testAuth(t, a.path)
	a.transport = fake
	if !a.linked(testSubject) || calls != 1 {
		t.Fatal("status should work offline")
	}
	if _, err := a.access(ctx, "other"); err == nil || calls != 1 {
		t.Fatal("unrelated user can refresh")
	}
	if token, err := a.access(ctx, testSubject); err != nil || token != "access-two" || calls != 2 {
		t.Fatal("refresh failed")
	}
	data, err := os.ReadFile(a.path)
	if err != nil || !strings.Contains(string(data), "refresh-two") {
		t.Fatal("missing rotation")
	}
	for _, forbidden := range []string{"refresh-one", "access-one", "access-two", "client-secret", testSubject} {
		if strings.Contains(string(data), forbidden) {
			t.Fatal("excess data persisted")
		}
	}
	info, err := os.Stat(a.path)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("token permissions")
	}
	if err := a.disconnect(testSubject); err != nil || a.linked(testSubject) {
		t.Fatal("disconnect failed")
	}
	if _, err := os.Stat(a.path); !os.IsNotExist(err) {
		t.Fatal("refresh token not removed")
	}
	if _, err := a.access(ctx, testSubject); err == nil || calls != 2 {
		t.Fatal("still linked")
	}
}

func TestOAuthRejectsBadConfiguration(t *testing.T) {
	a := testAuth(t, "")
	for _, bad := range []string{
		"http://fleet.example.org/oauth/tesla/callback", "https://bad@fleet.example.org/oauth/tesla/callback",
		"https://fleet.example.org:443/oauth/tesla/callback", "https://localhost/oauth/tesla/callback",
		"https://127.0.0.1/oauth/tesla/callback", "https://fleet.example.org/oauth/callback",
		testCallback + "/", testCallback + "?", testCallback + "?extra=1", testCallback + "#x",
	} {
		if _, err := newFleetAuth("client", "secret", bad, a.path, "synthetic", 1, "fixture-phone"); err == nil {
			t.Fatal("invalid redirect accepted")
		}
	}
	if err := os.WriteFile(a.path, []byte("invalid"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := newFleetAuth("client", "secret", testCallback, a.path, "synthetic", 1, "fixture-phone"); err == nil {
		t.Fatal("corrupt token ignored")
	}
	if err := os.Chmod(filepath.Dir(a.path), 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := newFleetAuth("client", "secret", testCallback, a.path+".other", "synthetic", 1, "fixture-phone"); err == nil {
		t.Fatal("public directory")
	}
}

func TestOAuthRefreshMustCommitBeforeUse(t *testing.T) {
	a := testAuth(t, "")
	ctx := context.Background()
	a.transport = tokenTransport(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(testTokens))}, nil
	})
	if err := a.finish(ctx, testSubject, loginState(t, a), "code"); err != nil {
		t.Fatal(err)
	}
	original := a.path
	if err := os.Symlink(original, original+".link"); err != nil {
		t.Fatal(err)
	}
	if _, err := newFleetAuth("client", "secret", testCallback, original+".link", "synthetic", 1, "fixture-phone"); err == nil {
		t.Fatal("unexpected link file")
	}
	a.path = filepath.Join(filepath.Dir(original), "missing", "token.json")
	a.expires = time.Now().Add(-time.Minute)
	a.transport = tokenTransport(func(req *http.Request) (*http.Response, error) {
		if req.ParseForm() != nil || req.PostForm.Get("refresh_token") != "refresh-one" {
			t.Fatal("stale access token was not refreshed")
		}
		body := strings.ReplaceAll(testTokens, "-one", "-two")
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
	})
	token, err := a.access(ctx, testSubject)
	checkOAuthError(t, err, "unavailable")
	if token != "" || a.link.Refresh != "refresh-one" || testAuth(t, original).link != a.link {
		t.Fatal("an uncommitted token was used")
	}
}

func TestPendingDirectoryChangeAllowsOnlyOwnerRemoval(t *testing.T) {
	a := testAuth(t, "")
	a.link = fleetLink{Owner: a.owner(testSubject), Refresh: "test-refresh"}
	a.token, a.expires = "test-access", time.Now().Add(time.Hour)
	path := a.path
	a.path = filepath.Join(filepath.Dir(path), "missing", "token.json")
	if a.syncDirectory(a.link.Owner) == nil || !a.linked(testSubject) || a.token != "" || a.link.Refresh != "" {
		t.Fatal("uncertain state must keep the owner and disable commands")
	}
	token, err := a.access(context.Background(), testSubject)
	checkOAuthError(t, err, "signIn")
	if token != "" || a.disconnect("another-owner") == nil {
		t.Fatal("unexpected access")
	}
	a.path = path
	if a.disconnect(testSubject) != nil || a.linked(testSubject) {
		t.Fatal("owner could not retry removal")
	}
}

func TestOAuthRejectsUnsafeResponsesAndDoesNotRetry(t *testing.T) {
	for _, tc := range []struct {
		status     int
		body, want string
	}{
		{0, "", "unavailable"}, {307, "", "unavailable"}, {400, "", "signIn"}, {401, "", "signIn"},
		{402, "", "billing"}, {408, "", "unavailable"}, {429, "", "rateLimited"}, {503, "sensitive diagnostic", "unavailable"},
		{200, "{}", "unavailable"}, {200, testTokens + strings.Repeat(" ", 65536), "unavailable"},
		{200, strings.ReplaceAll(testTokens, "vehicle_cmds", "other_vehicle_cmds"), "signIn"},
		{200, strings.ReplaceAll(testTokens, "vehicle_charging_cmds", "vehicle_location"), "signIn"},
		{200, strings.ReplaceAll(testTokens, "refresh-one", ""), "unavailable"},
		{200, strings.ReplaceAll(testTokens, "3600", "-1"), "unavailable"},
	} {
		ctx := context.Background()
		a := testAuth(t, "")
		state := loginState(t, a)
		calls := 0
		a.transport = tokenTransport(func(*http.Request) (*http.Response, error) {
			calls++
			if tc.status == 0 {
				return nil, errors.New("sensitive network diagnostic")
			}
			return &http.Response{StatusCode: tc.status, Header: http.Header{"Retry-After": {"37"}, "Location": {"https://other.example.org"}}, Body: io.NopCloser(strings.NewReader(tc.body))}, nil
		})
		err := a.finish(ctx, testSubject, state, "code")
		checkOAuthError(t, err, tc.want)
		if tc.status == 429 && err.(*commandError).retryAfter != 37 {
			t.Fatal("lost cooldown")
		}
		checkOAuthError(t, a.finish(ctx, testSubject, state, "code"), "rejected")
		if calls != 1 || a.linked(testSubject) {
			t.Fatal("retried or saved invalid credentials")
		}
		if _, err := os.Stat(a.path); !os.IsNotExist(err) {
			t.Fatal("private data was saved")
		}
	}
}
