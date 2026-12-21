package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestConsumptionReportEndpoint(t *testing.T) {
	verifier, token := accessAssertions(t)
	const email = "owner@example.test"
	owner, other := token(email, "app"), token("other@example.test", "app")
	scope, revision := strings.Repeat("b", 64), strings.Repeat("c", 64)
	previous, start, end := mcpMonth()
	report, err := decodeEngineReport(json.RawMessage(mcpFixture), "month", "America/Halifax", previous, start, end)
	if err != nil {
		t.Fatal(err)
	}
	var trace string
	var checks, staleAt int
	var paid, failFetch bool
	engine := &consumptionEngine{car: 31}
	engine.read = func(_ context.Context, period, gotScope string, since int64, version string, latest bool) (reportWindow, error) {
		trace += "check "
		checks++
		if latest != paid {
			t.Fatal("only analysis must require the latest completed period")
		}
		if checks == staleAt || period != "month" || gotScope != scope || since != start.Unix() || version != revision {
			return reportWindow{}, sql.ErrNoRows
		}
		return reportWindow{zone: report.Zone, previous: previous, end: end}, nil
	}
	engine.fetch = func(_ context.Context, car int, period, zone string, before, since, until time.Time) (engineReport, error) {
		trace += "fetch "
		if car != 31 || period != "month" || zone != report.Zone || !before.Equal(previous) || !since.Equal(start) || !until.Equal(end) {
			t.Fatal("MCP call lost the server-bound vehicle or reporting window")
		}
		if failFetch {
			return engineReport{}, errors.New("private source failure")
		}
		return report, nil
	}
	a := &archiveReader{emailDigest: fmt.Sprintf("%x", sha256.Sum256([]byte(email))), engine: engine, analysis: true,
		snapshot: func(context.Context) ([]byte, string, error) { return []byte("{}"), scope, nil }}
	analysis := &analysisService{engine: engine, reanalyze: true,
		read: func(context.Context, string, string, int64, string) (reportEvidence, error) {
			t.Fatal("configured MCP fell back to local analysis")
			return reportEvidence{}, unavailable
		},
		write: func(_ context.Context, e reportEvidence) (adviceResult, error) {
			trace += "analyze "
			if e.Current != report.Evidence.Current || e.Previous != report.Evidence.Previous || (e.frequency != "month" && (e.frequency != "" || e.focus != "")) {
				t.Fatal("analysis used evidence from a different report")
			}
			return adviceResult{Summary: sampleSummary, Detail: sampleDetail, Tasks: []string{"prices"},
				Charging: "Some prices are missing.", Focus: "Review the charging mix."}, nil
		},
	}
	request := func(method string, headers http.Header, want int, calls string) *httptest.ResponseRecorder {
		t.Helper()
		trace, checks, paid = "", 0, method == "POST"
		req := httptest.NewRequest(method, path, nil)
		req.Header = headers.Clone()
		w := httptest.NewRecorder()
		endpoint(verifier, func(context.Context) ([]byte, error) { return []byte("{}"), nil }, nil, nil, a)(w, req)
		if w.Code != want || strings.TrimSpace(trace) != calls || w.Header().Get("Cache-Control") != "private, no-store" ||
			(want >= 400 && w.Body.Len() != 0) || (want == 200 && w.Header().Get("Content-Type") != "application/json") {
			t.Fatalf("%s wanted %d and %q, got %d and %q (%d bytes)", method, want, calls, w.Code, trace, w.Body.Len())
		}
		return w
	}
	const auth = "Cf-Access-Jwt-Assertion"
	since := strconv.FormatInt(start.Unix(), 10)
	get := http.Header{auth: {owner}, "X-Drive-Consumption": {"month"}, "X-Drive-Start": {since},
		"X-Drive-Scope": {scope}, "X-Drive-Revision": {revision}}
	post := http.Header{auth: {owner}, "X-Drive-Consumption": {"1"}, "X-Drive-Report": {"month"},
		"X-Drive-Scope": {scope}, "X-Drive-Revision": {revision}, "X-Drive-Analysis": {since}}
	legacy := post.Clone()
	legacy.Del("X-Drive-Consumption")
	wantReport, _ := json.Marshal(report)
	ownerCaps := request("GET", http.Header{auth: {owner}}, 200, "").Header()
	if ownerCaps.Get("X-Drive-Consumption") != "1" || ownerCaps.Get("X-Drive-Advice") != "" ||
		request("GET", http.Header{auth: {other}}, 200, "").Header().Get("X-Drive-Consumption") != "" {
		t.Fatal("report access must be private and independent of advice")
	}
	if got := request("GET", get, 200, "check fetch check"); !bytes.Equal(bytes.TrimSpace(got.Body.Bytes()), wantReport) {
		t.Fatal("unexpected report payload")
	}
	request("POST", post, 405, "")
	a.advice = adviceHandler(nil, nil, analysis)
	a.analysis = false
	request("POST", post, 400, "")
	a.analysis = true
	for _, tc := range []struct {
		method, key string
		values      []string
		want        int
	}{
		{"GET", auth, nil, 401}, {"GET", auth, []string{other}, 403}, {"POST", auth, []string{other}, 403},
		{"GET", "Origin", []string{""}, 403}, {"POST", "Sec-Fetch-Site", []string{"same-site"}, 403},
		{"GET", "X-Drive-Consumption", []string{"day"}, 400}, {"GET", "X-Drive-Consumption", nil, 400},
		{"GET", "X-Drive-Start", []string{"0" + since}, 400}, {"GET", "X-Drive-Start", nil, 400},
		{"GET", "X-Drive-Scope", []string{"wrong"}, 400}, {"GET", "X-Drive-Revision", nil, 400},
		{"GET", "X-Drive-Archive", []string{"0"}, 400}, {"GET", "X-Drive-Cost", []string{"CAD"}, 400},
		{"GET", "X-Drive-Report", []string{"month"}, 400}, {"GET", "X-Drive-Reanalyze", []string{"1"}, 400},
		{"POST", "X-Drive-Start", []string{since}, 400}, {"POST", "X-Drive-Analysis", nil, 400},
		{"POST", "X-Drive-Consumption", []string{"month"}, 400}, {"POST", "X-Drive-Report", nil, 400},
	} {
		h := get.Clone()
		if tc.method == "POST" {
			h = post.Clone()
		}
		h[tc.key] = tc.values
		request(tc.method, h, tc.want, "")
	}
	for method, headers := range map[string]http.Header{"GET": get, "POST": post} {
		for key, values := range headers {
			if key != auth {
				h := headers.Clone()
				h.Add(key, values[0])
				request(method, h, 400, "")
			}
		}
		for _, key := range []string{"X-Drive-Scope", "X-Drive-Revision"} {
			h := headers.Clone()
			h.Set(key, strings.Repeat("f", 64))
			request(method, h, 409, "check")
		}
		staleAt = 2
		request(method, headers, 409, "check fetch check")
		staleAt, failFetch = 0, true
		request(method, headers, 503, "check fetch")
		failFetch = false
	}
	staleAt = 3
	request("POST", post, 409, "check fetch check analyze check")
	staleAt = 0
	a.advice = adviceHandler(nil, nil, analysis)
	request("GET", get, 200, "check fetch check")
	for i, headers := range []http.Header{post, legacy, post} {
		calls := "check fetch check check"
		if i < 2 {
			calls = "check fetch check analyze check"
		}
		w := request("POST", headers, 200, calls)
		var body map[string]json.RawMessage
		if json.Unmarshal(w.Body.Bytes(), &body) != nil || string(body["start"]) != since || body["summary"] == nil ||
			body["detail"] == nil || string(body["tasks"]) != `["prices"]` {
			t.Fatal("missing common analysis fields")
		}
		if i == 1 {
			if len(body) != 4 || w.Body.Len() > 2048 {
				t.Fatal("legacy analysis received the expanded payload")
			}
		} else if len(body) != 7 || !bytes.Equal(body["report"], wantReport) || body["charging"] == nil || body["focus"] == nil {
			t.Fatal("analysis missing the verified report or a section")
		}
	}
	// A cached analysis still needs fresh scope and revision checks.
	staleAt = 3
	request("POST", post, 409, "check fetch check check")
	staleAt, failFetch = 0, true
	request("POST", legacy, 503, "check fetch")
	a.engine, analysis.engine = nil, nil
	request("GET", get, 403, "")
	request("POST", post, 403, "")
	a.engine = &consumptionEngine{}
	analysis.engine = a.engine
	request("GET", get, 503, "")
	request("POST", post, 503, "")
	request("POST", legacy, 503, "")
}
