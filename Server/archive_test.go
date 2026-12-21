package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestArchiveConfig(t *testing.T) {
	for _, tc := range []struct{ enabled, owner string }{{"", ""}, {"true", ""}, {"1", ""}, {"1", "bad digest"}} {
		t.Setenv("DRIVE_ARCHIVE", tc.enabled)
		t.Setenv("DRIVE_ARCHIVE_OWNER", tc.owner)
		if configuredArchive(nil) != nil {
			t.Error("unexpected archive access")
		}
	}
	t.Setenv("DRIVE_ARCHIVE", "1")
	t.Setenv("DRIVE_ARCHIVE_OWNER", strings.Repeat("a", 64))
	t.Setenv("DRIVE_ADVICE", "0")
	if a := configuredArchive(nil); a == nil || a.advice != nil {
		t.Fatal("pinned archive should have advice off by default")
	}
	const approved = "global.anthropic.claude-sonnet-5-5"
	for _, tc := range []struct {
		flag, model string
		allowed     bool
	}{{"1", approved, true}, {"0", approved, false}, {"1", "anthropic.claude-sonnet-5-5", false}, {"1", approved + "-other", false}} {
		t.Setenv("DRIVE_ANALYSIS", tc.flag)
		t.Setenv("BEDROCK_MODEL", tc.model)
		for _, refresh := range []string{"", "0", "1", "true"} {
			t.Setenv("DRIVE_ANALYSIS_REFRESH", refresh)
			if a := configuredArchive(nil); a == nil || a.analysis != tc.allowed || a.reanalyze != (tc.allowed && refresh == "1") {
				t.Error("wrong model or refresh gate")
			}
		}
	}
}

func TestArchiveAccess(t *testing.T) {
	verifier, token := accessAssertions(t)
	const mail = "owner@example.test"
	digest := fmt.Sprintf("%x", sha256.Sum256([]byte(mail)))
	owner, other := token("Owner@example.test", "app"), token("other@example.test", "app")
	status := statusFixture(t, `{"carID":7,"locked":true}`)
	status.emailDigest = digest
	read := func(context.Context) ([]byte, error) { return []byte(statusBase), nil }
	scope := strings.Repeat("b", 64)
	a := &archiveReader{emailDigest: digest, snapshot: func(context.Context) ([]byte, string, error) {
		return []byte(statusBase), scope, nil
	}}
	a.read = func(_ context.Context, offset int64) ([]byte, error) {
		switch offset {
		case 0, 256:
			return []byte(fmt.Sprintf(`{"offset":%d,"scope":%q}`, offset, scope)), nil
		case 512:
			return []byte("invalid"), nil
		case 768:
			return []byte(`{"scope":"` + scope + `"}` + strings.Repeat(" ", maxArchivePage)), nil
		case 1024:
			return []byte("{}"), nil
		case 1280:
			return []byte(`{"scope":"invalid"}`), nil
		}
		return nil, errors.New("private diagnostics")
	}
	a.advice = func(w http.ResponseWriter, r *http.Request) {
		if deadline, ok := r.Context().Deadline(); !ok || time.Until(deadline) < 16*time.Second {
			t.Error("short advice deadline")
		}
		w.Write([]byte(r.Header.Get("X-Drive-Report")))
	}
	h := endpoint(verifier, read, &costEditor{emailDigest: digest}, status, a)
	request := func(handler http.HandlerFunc, method, auth, body string, headers http.Header, code int) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("Cf-Access-Jwt-Assertion", auth)
		for key, values := range headers {
			for _, value := range values {
				req.Header.Add(key, value)
			}
		}
		res := httptest.NewRecorder()
		handler(res, req)
		if res.Code != code || (code >= 400 && res.Body.Len() != 0) ||
			res.Header().Get("Cache-Control") != "private, no-store" || res.Header().Get("Vary") != "X-Drive-Archive" {
			t.Fatalf("%s %v: expected %d, got %d with %d bytes", method, headers, code, res.Code, res.Body.Len())
		}
		return res
	}
	snapshot := request(h, "GET", owner, "", nil, 200)
	if snapshot.Header().Get("X-Drive-Scope") != scope || snapshot.Header().Get("X-Drive-Archive") != "1" || snapshot.Header().Get("X-Drive-Advice") != "1" ||
		snapshot.Header().Get("X-Drive-Cost") != "CAD" || !strings.Contains(snapshot.Body.String(), `"locked":true`) {
		t.Fatal("missing owner capabilities")
	}
	written := http.Header{"X-Drive-Analysis": {"1700000000"}, "X-Drive-Report": {"month"}, "X-Drive-Revision": {strings.Repeat("f", 64)}}
	request(h, "POST", owner, "", written, 400)
	a.analysis = true
	if request(h, "GET", owner, "", nil, 200).Header().Get("X-Drive-Analysis") != "1" ||
		request(h, "GET", other, "", nil, 200).Header().Get("X-Drive-Analysis") != "" {
		t.Fatal("wrong analysis capability")
	}
	request(h, "POST", other, "", written, 403)
	request(h, "POST", owner, "", written, 200)
	request(h, "GET", owner, "", written, 400)
	repeat := written.Clone()
	repeat.Set("X-Drive-Reanalyze", "1")
	request(h, "POST", owner, "", repeat, 400)
	a.reanalyze = true
	if request(h, "GET", owner, "", nil, 200).Header().Get("X-Drive-Reanalyze") != "1" ||
		request(h, "GET", other, "", nil, 200).Header().Get("X-Drive-Reanalyze") != "" {
		t.Fatal("wrong refresh capability")
	}
	request(h, "POST", other, "", repeat, 403)
	request(h, "POST", owner, "", repeat, 200)
	request(h, "POST", owner, "", http.Header{"X-Drive-Report": {"week"}, "X-Drive-Reanalyze": {"1"}}, 400)
	request(h, "GET", owner, "", http.Header{"X-Drive-Reanalyze": {"1"}}, 400)
	for _, values := range [][]string{{""}, {"0"}, {"1", "1"}, {"true"}} {
		repeat["X-Drive-Reanalyze"] = values
		request(h, "POST", owner, "", repeat, 400)
	}
	a.reanalyze = false
	request(h, "POST", owner, "", http.Header{"X-Drive-Analysis": {"1700000000"}, "X-Drive-Report": {"month"}}, 400)
	request(h, "POST", owner, "", http.Header{"X-Drive-Revision": {scope}, "X-Drive-Report": {"month"}}, 400)
	a.analysis = false
	page, report := http.Header{"X-Drive-Archive": {"0"}}, http.Header{"X-Drive-Report": {"week"}}
	request(h, "GET", "", "", page, 401)
	request(h, "POST", "", "", report, 401)
	for _, auth := range []string{other, token("", "app"), token(mail, "org")} {
		res := request(h, "GET", auth, "", nil, 200)
		if res.Body.String() != statusBase || res.Header().Get("X-Drive-Scope")+res.Header().Get("X-Drive-Archive")+res.Header().Get("X-Drive-Advice")+res.Header().Get("X-Drive-Cost") != "" {
			t.Fatal("unexpected owner access")
		}
		request(h, "GET", auth, "", page, 403)
		request(h, "POST", auth, "", report, 403)
	}
	for _, offset := range []string{"0", "256"} {
		res := request(h, "GET", owner, "", http.Header{"X-Drive-Archive": {offset}}, 200)
		if res.Body.String() != `{"offset":`+offset+`,"scope":"`+scope+`"}` || res.Header().Get("Content-Type") != "application/json" ||
			res.Header().Get("X-Drive-Cost")+res.Header().Get("X-Drive-Advice")+res.Header().Get("X-Drive-Archive") != "" {
			t.Fatal("archive must be independent of status, editing and advice")
		}
	}
	for _, values := range [][]string{{""}, {"0", "256"}, {"00"}, {"-256"}, {"+256"}, {"1"}, {"0,256"}, {"9223372036854775808"}} {
		request(h, "GET", owner, "", http.Header{"X-Drive-Archive": values}, 400)
	}
	for _, offset := range []string{"512", "768", "1024", "1280", "1536"} {
		request(h, "GET", owner, "", http.Header{"X-Drive-Archive": {offset}}, 503)
	}
	request(h, "GET", owner, "body", page, 405)
	request(h, "PATCH", owner, "", page, 400)
	request(h, "GET", owner, "", report, 400)
	request(h, "POST", owner, "", page, 400)
	request(h, "POST", owner, "body", report, 405)
	request(h, "POST", owner, "", nil, 400)
	for _, key := range []string{"Origin", "Sec-Fetch-Site"} {
		request(h, "POST", owner, "", http.Header{key: {"", "unexpected"}, "X-Drive-Report": {"month"}}, 403)
	}
	for _, values := range [][]string{{""}, {"day"}, {"week", "month"}} {
		request(h, "POST", owner, "", http.Header{"X-Drive-Report": values}, 400)
	}
	for _, period := range []string{"week", "month", "year"} {
		res := request(h, "POST", owner, "", http.Header{"X-Drive-Report": {period}}, 200)
		if res.Body.String() != period {
			t.Fatal("wrong report")
		}
	}
	unpinned := endpoint(verifier, read, nil, nil, &archiveReader{read: a.read, advice: a.advice})
	request(unpinned, "GET", other, "", page, 403)
	request(unpinned, "GET", owner, "", page, 403)
	request(unpinned, "GET", token("", "app"), "", page, 403)
	request(unpinned, "GET", token("   ", "app"), "", page, 403)
	request(unpinned, "POST", owner, "", report, 405)
	if res := request(unpinned, "GET", other, "", nil, 200); res.Header().Get("X-Drive-Advice") != "" || res.Header().Get("X-Drive-Archive") != "" {
		t.Fatal("archive access without an owner")
	}
	for _, invalid := range []string{"", "7", strings.Repeat("F", 64), scope} {
		a.snapshot = func(context.Context) ([]byte, string, error) {
			if invalid == scope {
				return nil, invalid, errors.New("private diagnostics")
			}
			return []byte(statusBase), invalid, nil
		}
		res := request(h, "GET", owner, "", nil, 503)
		if res.Header().Get("X-Drive-Scope")+res.Header().Get("X-Drive-Archive")+res.Header().Get("X-Drive-Advice") != "" {
			t.Fatal("capabilities advertised on error")
		}
	}
	disabled := endpoint(verifier, read, nil, nil, nil)
	request(disabled, "GET", owner, "", page, 403)
	request(disabled, "POST", owner, "", report, 405)
}
