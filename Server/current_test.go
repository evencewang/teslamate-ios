package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

const progressScope = "1664a6e0ea12d234b4911d011800bb0f8c1101a0f9a49a91ee6e2493e34d8e7b" // car 31

func TestProgressConfig(t *testing.T) {
	for _, value := range []string{"", "0", "031", "-31", "+31", "31 ", "1.0", "2147483648"} {
		t.Setenv("DRIVE_PROGRESS_CAR_ID", value)
		if configuredProgress(nil) != nil {
			t.Fatal("invalid car enabled progress")
		}
	}
	t.Setenv("DRIVE_PROGRESS_CAR_ID", "31")
	t.Setenv("DRIVE_ARCHIVE_OWNER", strings.Repeat("a", 64))
	t.Setenv("DRIVE_ARCHIVE", "0")
	if configuredArchive(nil) != nil {
		t.Fatal("progress enabled without owner archive")
	}
	t.Setenv("DRIVE_ARCHIVE", "1")
	t.Setenv("DRIVE_ADVICE", "0")
	t.Setenv("DRIVE_MCP_REPORTS", "0")
	a := configuredArchive(nil)
	if a == nil || a.progress == nil || a.progress.scope != progressScope || a.progress.read == nil {
		t.Fatal("progress must match SQL int8send car scope without MCP or analysis")
	}
}

func TestOwnerOnlyProgress(t *testing.T) {
	const mail = "owner@example.test"
	const header, scope, auth = "X-Drive-Progress", "X-Drive-Scope", "Cf-Access-Jwt-Assertion"
	verifier, token := accessAssertions(t)
	owner, guest := token(mail, "app"), token("other@example.test", "app")
	digest := fmt.Sprintf("%x", sha256.Sum256([]byte(mail)))
	var reads int
	var raw []byte
	var dbErr error
	p := &progressReader{scope: progressScope, read: func(context.Context) ([]byte, error) {
		reads++
		return raw, dbErr
	}}
	activeScope := progressScope
	a := &archiveReader{emailDigest: digest, progress: p, snapshot: func(context.Context) ([]byte, string, error) {
		return []byte("{}"), activeScope, nil
	}, advice: func(http.ResponseWriter, *http.Request) { t.Fatal("progress triggered analysis") }}
	h := endpoint(verifier, func(context.Context) ([]byte, error) { return []byte("{}"), nil }, &costEditor{emailDigest: digest}, nil, a)
	request := func(method string, headers http.Header, body string, want int, payload string) http.Header {
		t.Helper()
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.Header = headers.Clone()
		w := httptest.NewRecorder()
		h(w, r)
		if w.Code != want || w.Body.String() != payload || w.Header().Get("Cache-Control") != "private, no-store" {
			t.Fatalf("wanted %d and %d bytes, got %d and %d bytes", want, len(payload), w.Code, w.Body.Len())
		}
		if want >= 400 && (w.Header().Get(header) != "" || w.Header().Get(scope) != "") {
			t.Fatal("disclosed progress capability on error")
		}
		return w.Header()
	}
	view := func(user string) bool {
		return request("GET", http.Header{auth: {user}}, "", 200, "{}").Get(header) == "1"
	}
	get := http.Header{auth: {owner}, header: {"1"}, scope: {progressScope}}
	if !view(owner) || view(guest) || view(token(mail, "org")) {
		t.Fatal("wrong snapshot capabilities")
	}
	activeScope = strings.Repeat("f", 64)
	if view(owner) {
		t.Fatal("advertised a different car")
	}
	activeScope = progressScope
	a.progress = nil
	if view(owner) {
		t.Fatal("advertised disabled feature")
	}
	request("GET", get, "", 403, "")
	a.progress = p
	request("POST", get, "", 400, "")
	request("PATCH", get, "", 400, "")
	request("GET", get, "body", 405, "")
	for _, tc := range []struct {
		key    string
		values []string
		code   int
	}{
		{auth, nil, 401}, {auth, []string{guest}, 403}, {auth, []string{token(mail, "org")}, 403},
		{auth, []string{owner, guest}, 403}, {"Origin", []string{""}, 403}, {"Sec-Fetch-Site", []string{"same-site"}, 403},
		{header, []string{""}, 400}, {header, []string{"01"}, 400}, {header, []string{"1", "1"}, 400},
		{scope, nil, 400}, {scope, []string{""}, 400}, {scope, []string{progressScope, progressScope}, 400},
		{scope, []string{"bad"}, 400}, {scope, []string{strings.Repeat("f", 64)}, 409},
	} {
		q := get.Clone()
		q[tc.key] = tc.values
		request("GET", q, "", tc.code, "")
	}
	for _, other := range []string{"Archive", "Report", "Analysis", "Revision", "Reanalyze", "Cost", "Consumption", "Start", "Extra"} {
		q := get.Clone()
		q.Set("X-Drive-"+other, "")
		request("GET", q, "", 400, "")
	}
	if reads != 0 {
		t.Fatal("premature progress query")
	}
	dbErr = sql.ErrNoRows
	request("GET", get, "", 409, "")
	dbErr = errors.New("private database failure")
	request("GET", get, "", 503, "")
	dbErr = nil
	for _, data := range []string{
		"", `{"status":"unknown"}`, `{"status":"ambiguous"}`, `{"status":"stale","ageSeconds":60}`,
		`{"status":"active","ageSeconds":59,"speedKmH":0}`,
		`{"status":"active","ageSeconds":0,"elapsedSeconds":0,"distanceKm":0,"speedKmH":12.5,"batteryDrop":0}`,
		`{"status":"active","ageSeconds":12,"elapsedSeconds":120,"distanceKm":2,"speedKmH":45,"batteryDrop":-1,"energyKWh":0.36,"consumptionWhKm":180,"energyDistanceKm":2,"energySource":"rated"}`,
	} {
		raw = []byte(data)
		if data == "" {
			raw = nil
			data = "null"
		}
		got := request("GET", get, "", 200, `{"currentDrive":`+data+`}`)
		if got.Get(header) != "1" || got.Get(scope) != progressScope || got.Get("Content-Type") != "application/json" ||
			got.Get("X-Drive-Archive")+got.Get("X-Drive-Advice")+got.Get("X-Drive-Cost") != "" {
			t.Fatal("unexpected progress headers")
		}
	}
}

func TestProgressEnergyCoverage(t *testing.T) {
	const measured = `{"status":"active","ageSeconds":0,"elapsedSeconds":120,"distanceKm":2.222,"energyKWh":0.3,"consumptionWhKm":150,"energyDistanceKm":1.999,"energySource":"rated"}`
	if !new(currentDrive).decode([]byte(measured)) {
		t.Fatal("rejected metre rounding at coverage boundary")
	}
	for _, change := range [][2]string{
		{"1.999", "1.998"}, {"1.999", "2.223"}, {"rated", "unknown"},
		{"0.3", "100000.01"}, {"150", "100000001"}, {"120", "2147483648"},
	} {
		if new(currentDrive).decode([]byte(strings.Replace(measured, change[0], change[1], 1))) {
			t.Fatal("accepted unsupported energy evidence")
		}
	}
}

const moving = `"elapsedSeconds":60,"distanceKm":1`
const downhill = `"energyKWh":-0.2,"consumptionWhKm":-200,"energyDistanceKm":1,"energySource":"power","regen":{"energyKWh":0.3,"dischargeKWh":0.1,"sharePercent":300,"coveragePercent":100}`
const acceleration = `"acceleration":{"hardEvents":2,"meanMps2":1.2,"peakMps2":4,"p95Mps2":2},"braking":{"hardEvents":0},"accelerationCoverage":90`

func TestProgressMotion(t *testing.T) {
	const partial = `"energyKWh":0.1,"energySource":"power","regen":{"energyKWh":0,"dischargeKWh":0.1,"coveragePercent":99.99}`
	const prefix = `{"status":"active","ageSeconds":5,`
	for _, data := range []string{
		moving + "," + downhill + "," + acceleration,
		moving + "," + downhill,
		moving + "," + acceleration,
		`"elapsedSeconds":120,"distanceKm":0.5,` + partial,
		moving + "," + strings.Replace(downhill, `"consumptionWhKm":-200,`, "", 1),
		moving + `,"energyKWh":0,"energySource":"power","regen":{"energyKWh":0.000001,"dischargeKWh":0.000003,"coveragePercent":90}`,
	} {
		p := progressReader{scope: progressScope, read: func(context.Context) ([]byte, error) { return []byte(prefix + data + "}"), nil }}
		req := httptest.NewRequest("GET", path, nil)
		req.Header.Set("X-Drive-Scope", progressScope)
		req.Header.Set("X-Drive-Progress", "1")
		w := httptest.NewRecorder()
		p.serve(w, req)
		if w.Code != 200 || w.Body.String() != `{"currentDrive":`+prefix+data+"}}" {
			t.Fatal("lost supported motion data")
		}
	}
	for _, invalid := range []string{
		downhill, `"elapsedSeconds":59,"distanceKm":1,` + downhill,
		`"elapsedSeconds":60,"distanceKm":0.499,` + acceleration,
		moving + `,"energyKWh":0,"energySource":"power"`,
		moving + `,"energyDistanceKm":1,` + partial,
		moving + `,"consumptionWhKm":100,` + partial,
		moving + `,"accelerationCoverage":99`,
		moving + `,"regen":null`,
		moving + `,"regen":{"energyKWh":0.000001,"dischargeKWh":0.000003,"coveragePercent":90}`,
		moving + `,"braking":{"hardEvents":0}`,
		moving + `,"regen":{"dischargeKWh":0.1,"coveragePercent":100}`,
	} {
		if new(currentDrive).decode([]byte(prefix + invalid + "}")) {
			t.Fatal("accepted incomplete motion evidence")
		}
	}
}

func TestProgressMotionFieldGuards(t *testing.T) {
	const row = `{"status":"active","ageSeconds":0,` + moving + "," + downhill + "," + acceleration + "}"
	for _, change := range [][2]string{
		{`"coveragePercent":100`, `"coveragePercent":99.99`},
		{`"coveragePercent":100`, `"coveragePercent":100,"driveId":3`},
		{`"energyDistanceKm":1`, `"energyDistanceKm":2`},
		{`"energyKWh":0.3`, `"energyKWh":-0.3`},
		{"0.3", "0.3000001"}, {"0.3", "100001"}, {"0.1", "0.099999"}, {"0.1", "100001"},
		{"-0.2", "-0.2001"}, {"-0.2", "-0.199"}, {"-0.2", "-100001"}, {"-200", "-200.04"}, {"-200", "100000001"},
		{"300", "-1"}, {"300", "100000001"}, {"300", `300,"sharePercent":300`},
		{`"accelerationCoverage":90`, `"accelerationCoverage":89.99`},
		{`"accelerationCoverage":90`, `"accelerationCoverage":99.999`},
		{`"accelerationCoverage":90`, `"accelerationCoverage":100.01`},
		{`,"accelerationCoverage":90`, ""}, {`,"braking":{"hardEvents":0}`, ""},
		{`"hardEvents":2`, `"hardEvents":-1`}, {`"hardEvents":2`, `"hardEvents":100001`},
		{`"hardEvents":2`, `"hardEvents":2,"time":3`}, {`"hardEvents":2`, `"hardEvents":2,"hardEvents":3`},
		{`"hardEvents":0`, `"hardEvents":0,"p95Mps2":2`}, {`"hardEvents":0`, `"hardEvents":0,"meanMps2":0`},
		{`"meanMps2":1.2,`, ""}, {`"meanMps2":1.2`, `"meanMps2":-1`},
		{`"peakMps2":4`, `"peakMps2":279`}, {`"p95Mps2":2`, `"p95Mps2":5`},
	} {
		bad := strings.Replace(row, change[0], change[1], 1)
		if bad == row || new(currentDrive).decode([]byte(bad)) {
			t.Errorf("expected rejection of %s changed to %s", change[0], change[1])
		}
	}
}

func TestProgressRejectsMalformedRows(t *testing.T) {
	const prefix = `{"status":"active","ageSeconds":1,`
	for _, row := range []string{
		"", "null", "{}", `{"status":"closed"}`, `{"status":"active"}`, `{"status":"active","ageSeconds":60}`,
		`{"status":"stale","ageSeconds":59}`, `{"status":"stale","ageSeconds":2147483648}`, `{"status":"unknown","ageSeconds":0}`, `{"status":"stale","ageSeconds":90,"speedKmH":1}`,
		`{"status":"ambiguous","distanceKm":null}`, `{"status":"unknown"}{}`, strings.Repeat(" ", maxProgress) + `{"status":"unknown"}`,
		prefix + `"speedKmH":501}`, prefix + `"speedKmH":"1"}`, prefix + `"speedKmH":-1}`, prefix + `"speedKmH":1,"speedKmH":2}`,
		prefix + `"SpeedKmH":20}`, prefix + `"ageSeconds":10}`, prefix + `"elapsedSeconds":-1}`, prefix + `"distanceKm":2}`, prefix + `"elapsedSeconds":1,"distanceKm":-1}`,
		prefix + `"batteryDrop":-101}`, prefix + `"batteryDrop":1.3}`, prefix + `"energySource":"rated"}`, prefix + `"energyKWh":1}`,
		prefix + `"driveId":1}`, prefix + `"start":1}`, prefix + `"latitude":1}`, prefix + `"rows":[]}`, prefix + `"powerKw":0}`,
	} {
		p := progressReader{scope: progressScope, read: func(context.Context) ([]byte, error) { return []byte(row), nil }}
		req := httptest.NewRequest("GET", path, nil)
		req.Header.Set("X-Drive-Scope", progressScope)
		req.Header.Set("X-Drive-Progress", "1")
		w := httptest.NewRecorder()
		p.serve(w, req)
		if w.Code != 503 || w.Body.Len() != 0 || w.Header().Get("X-Drive-Progress") != "" {
			t.Fatal("leaked a malformed or private progress value")
		}
	}
}
