package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/evencewang/teslamate-ios/Mobile"
	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
)

func TestMobileSnapshotOwnerFeatures(t *testing.T) {
	const api, issuer, standard = "mobile.example.test", "login.example.test", "cars.example.test"
	const mail, assertion = "owner@example.test", "Cf-Access-Jwt-Assertion"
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
	bearer := func(subject string) string {
		t.Helper()
		now := time.Now()
		token, err := jwt.Signed(signer).Claims(jwt.Claims{
			Issuer: "https://" + issuer, Subject: subject, Audience: jwt.Audience{"https://" + api},
			IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(time.Minute)),
		}).Serialize()
		if err != nil {
			t.Fatal(err)
		}
		return "Bearer " + token
	}
	owner, guest := bearer("drive-owner"), bearer("viewer")
	verifier, access := accessAssertions(t)
	cfOwner, cfGuest := access(mail, "app"), access("other@example.test", "app")
	digest, scope := fmt.Sprintf("%x", sha256.Sum256([]byte(mail))), carScope(7)
	status := statusFixture(t, `{"carID":7,"locked":true}`)
	status.emailDigest = digest
	var saves, reports int
	editor := &costEditor{emailDigest: digest, save: func(context.Context, int32, int64, *int64, int32) (bool, error) {
		saves++
		return true, nil
	}}
	previous, start, end := mcpMonth()
	report := syntheticAnalysis(t).Report
	archive := &archiveReader{
		emailDigest: digest,
		analysis:    true,
		reanalyze:   true,
		snapshot:    func(context.Context) ([]byte, string, error) { return []byte(statusBase), scope, nil },
		read:        func(context.Context, int64) ([]byte, error) { return []byte(`{"scope":"` + scope + `"}`), nil },
		progress:    &progressReader{scope: scope, read: func(context.Context) ([]byte, error) { return nil, nil }},
		library:     newLibrary(libraryDir(t), digest, scope, func(context.Context) (string, error) { return scope, nil }),
		advice: func(w http.ResponseWriter, r *http.Request) {
			reports++
			if !mobile.Authorized(r.Context()) || r.Header.Get("Authorization") != "" {
				t.Fatal("report handler did not receive a verified owner with the bearer removed")
			}
			w.WriteHeader(204)
		},
		engine: &consumptionEngine{car: 7,
			read: func(context.Context, string, string, int64, string, bool) (reportWindow, error) {
				return reportWindow{zone: report.Zone, previous: previous, end: end}, nil
			},
			fetch: func(context.Context, int, string, string, time.Time, time.Time, time.Time) (engineReport, error) {
				return *report, nil
			}},
	}
	read := func(context.Context) ([]byte, error) { return []byte("{}"), nil }
	h := mobile.Configure(endpoint(verifier, read, editor, status, archive))
	call := func(host, method, auth, body string, headers http.Header, want int) *httptest.ResponseRecorder {
		t.Helper()
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.Host = host
		if headers != nil {
			r.Header = headers.Clone()
		}
		if auth != "" {
			r.Header.Add("Authorization", auth)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want || w.Header().Get("Cache-Control") != "private, no-store" ||
			want >= 400 && (w.Body.Len() != 0 || w.Header().Get("X-Drive-Scope") != "") {
			t.Fatalf("%s %s: wanted %d, got %d with %d bytes", method, host, want, w.Code, w.Body.Len())
		}
		return w
	}
	call(api, "GET", "", "", nil, 401)
	call(api, "GET", guest, "", nil, 401)
	call(api, "GET", owner, "", http.Header{"Authorization": {owner}}, 401)
	call(api, "GET", owner, "", http.Header{assertion: {cfOwner}}, 403)
	call(api, "GET", owner, "", http.Header{"Cookie": {"CF_Authorization=fixture"}}, 403)
	call(standard, "GET", owner, "", nil, 401)
	cf := call(standard, "GET", "", "", http.Header{assertion: {cfOwner}}, 200)
	got := call(api, "GET", owner, "", nil, 200)
	if got.Body.String() != cf.Body.String() || !strings.Contains(got.Body.String(), `"locked":true`) ||
		got.Header().Get("X-Drive-Scope") != scope || got.Header().Get("X-Drive-Cost") != "CAD" {
		t.Fatal("mobile snapshot does not match the configured owner")
	}
	for _, name := range []string{"Archive", "Advice", "Progress", "Saved", "Consumption", "Analysis", "Reanalyze"} {
		if got.Header().Get("X-Drive-"+name) != "1" || cf.Header().Get("X-Drive-"+name) != "1" {
			t.Fatalf("missing owner capability %s", name)
		}
	}
	const cost = `{"chargeID":7,"startMicros":1704067200123456,"previousCents":null,"totalCents":1099}`
	price := http.Header{"X-Drive-Cost": {"CAD"}, "Content-Type": {"application/json"}}
	since, revision := strconv.FormatInt(start.Unix(), 10), strings.Repeat("c", 64)
	for _, tc := range []struct {
		method, body string
		headers      http.Header
		want         int
		contains     string
	}{
		{"GET", "", http.Header{"X-Drive-Archive": {"0"}}, 200, scope},
		{"GET", "", http.Header{"X-Drive-Progress": {"1"}, "X-Drive-Scope": {scope}}, 200, `"currentDrive":null`},
		{"GET", "", http.Header{"X-Drive-Saved": {"first"}, "X-Drive-Scope": {scope}}, 200, `"items":[]`},
		{"GET", "", http.Header{"X-Drive-Consumption": {"month"}, "X-Drive-Start": {since},
			"X-Drive-Scope": {scope}, "X-Drive-Revision": {revision}}, 200, `"frequency":"month"`},
		{"POST", "", http.Header{"X-Drive-Report": {"month"}, "X-Drive-Analysis": {since}, "X-Drive-Reanalyze": {"1"},
			"X-Drive-Scope": {scope}, "X-Drive-Revision": {revision}, "X-Drive-Consumption": {"saved"}}, 204, ""},
		{"PATCH", cost, price, 204, ""},
	} {
		call(api, tc.method, guest, tc.body, tc.headers, 401)
		other := tc.headers.Clone()
		other.Set(assertion, cfGuest)
		call(standard, tc.method, "", tc.body, other, 403)
		if result := call(api, tc.method, owner, tc.body, tc.headers, tc.want); !strings.Contains(result.Body.String(), tc.contains) {
			t.Fatalf("missing mobile response field %s", tc.contains)
		}
	}
	editor.emailDigest, status.emailDigest = strings.Repeat("f", 64), strings.Repeat("f", 64)
	limited := call(api, "GET", owner, "", nil, 200)
	if limited.Body.String() != statusBase || limited.Header().Get("X-Drive-Cost") != "" {
		t.Fatal("mobile owner inherited another account's status or cost permission")
	}
	call(api, "PATCH", owner, cost, price, 403)
	h = mobile.Configure(endpoint(verifier, read, editor, status, nil))
	call(api, "GET", owner, "", nil, 403)
	if saves != 1 || reports != 1 {
		t.Fatal("unexpected save or report request")
	}
}
