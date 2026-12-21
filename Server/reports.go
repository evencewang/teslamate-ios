package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

// Bounds are computed in the reader's reporting zone, independently of the
// phone's clock. The database chooses the scope, never the request's car ID.
const reportBoundsQuery = `
WITH requested AS (
 SELECT date_trunc($2::text, to_timestamp($1)::timestamp) AS local_start,
   CASE $2::text WHEN 'week' THEN interval '1 week' WHEN 'month' THEN interval '1 month'
     WHEN 'year' THEN interval '1 year' END AS step
 FROM atrium_mobile.archive_scope
 WHERE scope = $3 AND scope = encode(sha256(int8send($4::bigint)), 'hex')
   AND (SELECT payload->>'version' FROM atrium_mobile.archive_pages WHERE page_offset=0) = $5
), markers AS (
 SELECT n, local_start + n * step AS boundary
 FROM requested CROSS JOIN generate_series(-1,1) n
), instants AS (
 -- Match MCP at skipped and repeated local midnights.
 SELECT n, CASE WHEN earlier::timestamp = boundary THEN earlier ELSE boundary::timestamptz END AS instant
 FROM markers CROSS JOIN LATERAL (
   SELECT (boundary - interval '1 day')::timestamptz + interval '24 hours' AS earlier
 ) first_offset
)
SELECT current_setting('TimeZone'), a.instant, c.instant
FROM instants a, instants b, instants c
WHERE a.n=-1 AND b.n=0 AND c.n=1 AND b.instant=to_timestamp($1) AND c.instant <= now()
  AND (NOT $6::boolean OR (SELECT local_start + step FROM requested) = date_trunc($2, now()::timestamp))`

type reportWindow struct {
	zone          string
	previous, end time.Time
}

type consumptionEngine struct {
	read  func(context.Context, string, string, int64, string, bool) (reportWindow, error)
	fetch func(context.Context, int, string, string, time.Time, time.Time, time.Time) (engineReport, error)
	car   int
}

func configuredEngine(db *sql.DB) *consumptionEngine {
	if os.Getenv("DRIVE_MCP_REPORTS") != "1" {
		return nil
	}
	car, err := strconv.Atoi(os.Getenv("MCP_REPORT_CAR_ID"))
	key, keyErr := os.ReadFile("/run/secrets/mcp-report-key")
	client := newReportClient(os.Getenv("MCP_REPORT_HOST"), strings.TrimSpace(string(key)))
	// A broken opt-in must not silently switch paid calls to the local calculator.
	if err != nil || car < 1 || car > 32767 || keyErr != nil || client == nil {
		return &consumptionEngine{}
	}
	return &consumptionEngine{car: car, fetch: client.fetch, read: func(ctx context.Context, period, scope string, start int64, revision string, latest bool) (reportWindow, error) {
		var w reportWindow
		err := db.QueryRowContext(ctx, reportBoundsQuery, start, period, scope, car, revision, latest).Scan(&w.zone, &w.previous, &w.end)
		return w, err
	}}
}

func (engine *consumptionEngine) load(ctx context.Context, period, scope string, start int64, revision string, latest bool) (engineReport, error) {
	if engine == nil || engine.read == nil || engine.fetch == nil || start <= 0 || start > 253402300799 ||
		!hexSecret.MatchString(scope) || !hexSecret.MatchString(revision) || (period != "week" && period != "month" && period != "year") {
		return engineReport{}, unavailable
	}
	w, err := engine.read(ctx, period, scope, start, revision, latest)
	if err != nil {
		return engineReport{}, err
	}
	report, err := engine.fetch(ctx, engine.car, period, w.zone, w.previous, time.Unix(start, 0), w.end)
	if err != nil {
		return engineReport{}, unavailable
	}
	// The archive and the MCP calculation use separate read-only snapshots.
	if _, err = engine.read(ctx, period, scope, start, revision, latest); err != nil {
		return engineReport{}, err
	}
	return report, nil
}

func reportError(w http.ResponseWriter, err error) {
	if errors.Is(err, sql.ErrNoRows) {
		w.WriteHeader(http.StatusConflict)
	} else {
		w.WriteHeader(http.StatusServiceUnavailable)
	}
}

func (engine *consumptionEngine) serve(w http.ResponseWriter, r *http.Request) {
	h := r.Header
	raw := h.Get("X-Drive-Start")
	start, err := strconv.ParseInt(raw, 10, 64)
	freq := h.Get("X-Drive-Consumption")
	if err != nil || start <= 0 || strconv.FormatInt(start, 10) != raw || (freq != "week" && freq != "month" && freq != "year") ||
		len(h.Values("X-Drive-Scope")) != 1 || !hexSecret.MatchString(h.Get("X-Drive-Scope")) ||
		!hexSecret.MatchString(h.Get("X-Drive-Revision")) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	report, err := engine.load(r.Context(), freq, h.Get("X-Drive-Scope"), start, h.Get("X-Drive-Revision"), false)
	if err != nil {
		reportError(w, err)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(report)
}
