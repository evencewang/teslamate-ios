package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func syntheticAnalysis(t *testing.T) adviceResult {
	t.Helper()
	previous, start, end := mcpMonth()
	report, err := decodeEngineReport(json.RawMessage(mcpFixture), "month", "America/Halifax", previous, start, end)
	if err != nil {
		t.Fatal(err)
	}
	return adviceResult{Report: &report, Start: report.Start, Tasks: []string{"prices"},
		Summary: sampleSummary, Detail: sampleDetail, Charging: "Some prices are missing.", Focus: "Review the charging mix."}
}

func libraryDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestLibraryVersionsAndPagination(t *testing.T) {
	dir := libraryDir(t)
	scope := carScope(1)
	l := newLibrary(dir, "first", scope, nil)
	r := syntheticAnalysis(t)
	key := analysisKey(r.Report, adviceInput{})
	save := func() (string, error) {
		page, err := l.page("", key)
		if err != nil {
			return "", err
		}
		f, err := l.prepare()
		if err != nil {
			return "", err
		}
		defer discardPending(f)
		return l.save(f, max(page.newest, time.Now().Add(time.Second).UnixNano()), key, r)
	}
	var ids []string
	for i := 0; i < libraryPageSize+2; i++ {
		id, err := save()
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	if err := os.WriteFile(filepath.Join(dir, ".pending-interrupted"), []byte("incomplete"), 0600); err != nil {
		t.Fatal(err)
	}
	first, err := l.page("", "")
	if err != nil || !first.More || len(first.Items) != libraryPageSize || first.Items[0].ID != ids[len(ids)-1] {
		t.Fatal("first page", err)
	}
	if _, err := save(); err != nil {
		t.Fatal(err)
	}
	next, err := l.page(first.Items[len(first.Items)-1].ID, "")
	if err != nil || next.More || len(next.Items) != 2 || next.Items[0].ID != ids[1] || next.Items[1].ID != ids[0] {
		t.Fatal("unstable cursor", err)
	}
	for _, other := range []*reportLibrary{newLibrary(dir, "second", scope, nil), newLibrary(dir, "first", carScope(2), nil)} {
		if page, err := other.page("", ""); err != nil || len(page.Items) != 0 {
			t.Fatal("cross-namespace read")
		}
	}
	files, err := l.files()
	if err != nil {
		t.Fatal(err)
	}
	latest := filepath.Join(dir, files[len(files)-1].Name())
	stat, err := os.Stat(latest)
	if err != nil || stat.Mode().Perm() != 0600 {
		t.Fatal("permissions")
	}
	if err := os.WriteFile(latest, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := l.page("", ""); err == nil {
		t.Fatal("accepted damaged record")
	}
	if err := os.Remove(latest); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, files[1].Name()), latest); err != nil {
		t.Fatal(err)
	}
	if _, err := l.page("", ""); err == nil {
		t.Fatal("accepted a link")
	}
}

func TestSavedAnalysisOwnerLifecycle(t *testing.T) {
	verifier, token := accessAssertions(t)
	const email = "owner@example.test"
	owner, guest := token(email, "app"), token("other@example.test", "app")
	digest := fmt.Sprintf("%x", sha256.Sum256([]byte(email)))
	scope, revision := carScope(1), strings.Repeat("c", 64)
	current := scope
	dir := libraryDir(t)
	lib := newLibrary(dir, digest, scope, func(context.Context) (string, error) { return current, nil })
	r := syntheticAnalysis(t)
	previous, start, end := mcpMonth()
	original := start
	var calls, reads int
	var fail, stale, allowLatest bool
	engine := &consumptionEngine{car: 1,
		read: func(_ context.Context, period, car string, since int64, rev string, latest bool) (reportWindow, error) {
			reads++
			if latest && !allowLatest || period != "month" || car != scope || since != start.Unix() || rev != revision || stale && reads == 3 {
				return reportWindow{}, sql.ErrNoRows
			}
			return reportWindow{zone: r.Report.Zone, previous: previous, end: end}, nil
		},
		fetch: func(context.Context, int, string, string, time.Time, time.Time, time.Time) (engineReport, error) {
			return *r.Report, nil
		},
	}
	analysis := &analysisService{library: lib, engine: engine, reanalyze: true,
		write: func(context.Context, reportEvidence) (adviceResult, error) {
			calls++
			if fail {
				return adviceResult{}, unavailable
			}
			result := r
			result.Report = nil
			return result, nil
		},
	}
	a := &archiveReader{emailDigest: digest, library: lib, engine: engine, analysis: true, reanalyze: true,
		advice:   adviceHandler(nil, nil, analysis),
		snapshot: func(context.Context) ([]byte, string, error) { return []byte("{}"), current, nil }}
	req := func(method string, headers http.Header, status int) *httptest.ResponseRecorder {
		t.Helper()
		reads = 0
		request := httptest.NewRequest(method, path, nil)
		request.Header = headers.Clone()
		w := httptest.NewRecorder()
		endpoint(verifier, func(context.Context) ([]byte, error) { return []byte("{}"), nil }, nil, nil, a)(w, request)
		if w.Code != status || w.Header().Get("Cache-Control") != "private, no-store" ||
			status != 200 && (w.Body.Len() != 0 || w.Header().Get("X-Drive-Saved") != "") {
			t.Fatalf("expected %d, got %d with %d bytes", status, w.Code, w.Body.Len())
		}
		for _, private := range []string{owner, scope, digest, "private source text", "carId", "latitude", "route"} {
			if strings.Contains(w.Body.String(), private) {
				t.Fatal("private data in response")
			}
		}
		return w
	}
	const auth = "Cf-Access-Jwt-Assertion"
	if req("GET", http.Header{auth: {owner}}, 200).Header().Get("X-Drive-Saved") != "1" ||
		req("GET", http.Header{auth: {guest}}, 200).Header().Get("X-Drive-Saved") != "" {
		t.Fatal("wrong capability")
	}
	h := http.Header{auth: {owner}, "X-Drive-Saved": {"first"}, "X-Drive-Scope": {scope}}
	for _, test := range []struct {
		k      string
		v      []string
		status int
	}{
		{auth, nil, 401}, {auth, []string{guest}, 403}, {auth, []string{owner, owner}, 403},
		{"Origin", []string{""}, 403}, {"Sec-Fetch-Site", []string{"same-origin"}, 403},
		{"X-Drive-Progress", []string{"1"}, 400}, {"X-Drive-Consumption", []string{"month"}, 400},
		{"X-Drive-Archive", []string{"0"}, 400}, {"X-Drive-Reanalyze", []string{"1"}, 400},
		{"X-Drive-Scope", nil, 400}, {"X-Drive-Scope", []string{scope, scope}, 400},
		{"X-Drive-Scope", []string{carScope(2)}, 409},
		{"X-Drive-Saved", []string{"../key"}, 400}, {"X-Drive-Saved", []string{"first", "first"}, 400},
	} {
		next := h.Clone()
		next[test.k] = test.v
		req("GET", next, test.status)
	}
	req("POST", h, 400)
	current = carScope(2)
	req("GET", h, 409)
	current = scope
	list := func(count int) libraryPage {
		t.Helper()
		w := req("GET", h, 200)
		var page libraryPage
		if w.Header().Get("X-Drive-Scope") != scope || w.Header().Get("X-Drive-Saved") != "1" ||
			json.Unmarshal(w.Body.Bytes(), &page) != nil || page.Items == nil || len(page.Items) != count || reads != 0 {
			t.Fatal("invalid page or extra read")
		}
		return page
	}
	list(0)
	post := http.Header{auth: {owner}, "X-Drive-Report": {"month"}, "X-Drive-Scope": {scope}, "X-Drive-Revision": {revision},
		"X-Drive-Analysis": {strconv.FormatInt(start.Unix(), 10)}, "X-Drive-Consumption": {"saved"}}
	a.library = nil
	req("POST", post, 400)
	if calls != 0 || reads != 0 {
		t.Fatal("saved generation reached a downgraded reader")
	}
	a.library = lib
	legacy := post.Clone()
	legacy.Del("X-Drive-Consumption")
	req("POST", legacy, 409)
	first := req("POST", post, 200)
	id := first.Header().Get("X-Drive-Saved")
	if !savedID.MatchString(id) || list(1).Items[0].ID != id || calls != 1 {
		t.Fatal("not persisted")
	}
	// Recreate the service with empty in-memory caches.
	a.advice = adviceHandler(nil, nil, analysis)
	repeat := req("POST", post, 200)
	if calls != 1 || repeat.Body.String() != first.Body.String() || repeat.Header().Get("X-Drive-Saved") != id {
		t.Fatal("cache missed after restart")
	}
	post.Set("X-Drive-Reanalyze", "1")
	fail = true
	req("POST", post, 503)
	fail = false
	stale = true
	req("POST", post, 409)
	stale = false
	list(1)
	r.Detail = "This version uses the updated information."
	r.Report.Evidence.Current.KnownCost = tenth(21)
	second := req("POST", post, 200)
	page := list(2)
	if page.Items[0].ID != second.Header().Get("X-Drive-Saved") || page.Items[1].ID != id ||
		page.Items[0].Result.Detail != r.Detail || page.Items[1].Result.Detail != sampleDetail ||
		page.Items[1].Result.Report.Evidence.Current.KnownCost.Float64 != 7.5 ||
		page.Items[0].Result.Report.Evidence.Current.KnownCost.Float64 != 21 || calls != 4 {
		t.Fatal("version replaced")
	}
	req("POST", post, 200)
	// The last allowed call is for another month. It must neither grant a
	// fresh allowance nor erase the previous month's baseline for corrections.
	start = end
	post.Set("X-Drive-Analysis", strconv.FormatInt(start.Unix(), 10))
	r.Report.Start = start.Unix()
	r.Report.End = end.AddDate(0, 1, 0).Unix()
	r.Report.PreviousStart = original.Unix()
	req("POST", post, 200)
	req("POST", post, 429)
	start = original
	post.Set("X-Drive-Analysis", strconv.FormatInt(start.Unix(), 10))
	r.Report.Start = start.Unix()
	r.Report.End = end.Unix()
	r.Report.PreviousStart = previous.Unix()
	req("POST", post, 429)
	list(4)
	if calls != 6 {
		t.Fatal("library bypassed budget")
	}
	// The latest and saved clients must share one correction even across response formats.
	allowLatest = true
	latest := post.Clone()
	latest.Set("X-Drive-Consumption", "1")
	legacy.Set("X-Drive-Reanalyze", "1")
	r.Report.Evidence.Current.KnownCost = tenth(23)
	req("POST", latest, 200)
	req("POST", post, 429)
	req("POST", legacy, 429)
	list(5)
	if err := os.Chmod(dir, 0755); err != nil {
		t.Fatal(err)
	}
	req("GET", h, 503)
	req("POST", post, 507)
	if calls != 7 {
		t.Fatal("called model with insecure storage")
	}
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	fail = true
	r.Report.Evidence.Previous.GridKWh = tenth(12)
	req("POST", legacy, 503)
	req("POST", post, 429)
	req("POST", latest, 429)
	if calls != 8 {
		t.Fatal("failed new-input attempt unlocked a second retry")
	}
	a.advice = nil
	list(5)
}
