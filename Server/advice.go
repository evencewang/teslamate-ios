package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// No dates, identifiers, prices, routes or client-supplied text enter the model request.
type reportCounts struct {
	Trips       int `json:"trips"`
	Measured    int `json:"measuredTrips"`
	Consumption int `json:"energyTrips"`
	Charges     int `json:"charges"`
	Priced      int `json:"pricedCharges"`
	Paired      int `json:"pairedCharges"`
	Range       int `json:"rangeCharges"`
}

func (r reportCounts) choices() []string {
	var ids []string
	if r.Charges > r.Priced {
		ids = append(ids, "prices")
	}
	if r.Trips > r.Measured {
		ids = append(ids, "distance")
	}
	if r.Measured > r.Consumption {
		ids = append(ids, "coverage")
	}
	if r.Consumption > 1 {
		ids = append(ids, "usage")
	}
	if r.Paired > 1 {
		ids = append(ids, "charging")
	}
	if r.Range > 1 {
		ids = append(ids, "range")
	}
	return ids
}

const reportQuery = `
WITH bounds AS (
    SELECT date_trunc($1::text, now()) AS until,
           date_trunc($1::text, now()) - CASE $1::text WHEN 'week' THEN interval '1 week'
               WHEN 'month' THEN interval '1 month' WHEN 'year' THEN interval '1 year' END AS since
)
SELECT extract(epoch FROM since)::bigint,
       count(*) FILTER (WHERE kind='trip'), count(distance),
       count(*) FILTER (WHERE distance > 0 AND energy > 0),
       count(*) FILTER (WHERE kind='charge'), count(cost),
       count(*) FILTER (WHERE charge_energy_used > 0 AND charge_energy_added BETWEEN 0 AND charge_energy_used),
       count(*) FILTER (WHERE end_battery_level BETWEEN 50 AND 100 AND finish > 0)
FROM bounds CROSS JOIN atrium_mobile.archive_scope LEFT JOIN atrium_mobile.archive
    ON end_date AT TIME ZONE 'UTC' >= since AND end_date AT TIME ZONE 'UTC' < until
WHERE scope = $2
GROUP BY since`

var unavailable = errors.New("unavailable")
var regionName = regexp.MustCompile("^[a-z]{2}-[a-z]+-[0-9]$")
var modelName = regexp.MustCompile("^[a-z0-9][a-z0-9.:-]{1,126}$")

type bedrock struct {
	client       *http.Client
	url, key     string
	betweenTools bool
}

func newBedrock(region, model, key string) *bedrock {
	if !regionName.MatchString(region) || !modelName.MatchString(model) ||
		len(key) > 8192 || !regexp.MustCompile("^ABSK[A-Za-z0-9/+_=-]{20,}$").MatchString(key) {
		return nil
	}
	return &bedrock{
		client: &http.Client{
			Timeout:       14 * time.Second,
			Transport:     &http.Transport{DisableKeepAlives: true},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
		url:          "https://bedrock-runtime." + region + ".amazonaws.com/model/" + model + "/converse",
		key:          key,
		betweenTools: model == "anthropic.claude-sonnet-5-5" || strings.HasSuffix(model, ".anthropic.claude-sonnet-5-5"),
	}
}

// A fixed schema avoids creating a different provider grammar for every set of counts.
const choiceSchema = `{"type":"object","properties":{"tasks":{"type":"array","minItems":1,"items":{"type":"string","enum":["prices","distance","coverage","usage","charging","range"]}}},"required":["tasks"],"additionalProperties":false}`

func (b *bedrock) recommend(ctx context.Context, counts reportCounts) ([]string, error) {
	choices := counts.choices()
	if len(choices) == 0 {
		return nil, unavailable
	}
	input, _ := json.Marshal(struct {
		Counts   reportCounts
		Eligible []string
	}{counts, choices})
	prompt := "Select up to two useful report follow-ups, in priority order, only from Eligible. " +
		"prices: review unpriced sessions, distance: review missing km, coverage: check missing energy, " +
		"usage: compare driving consumption, charging: compare grid to battery, range: review projected full range. " +
		"Prioritize material data gaps. Use only these aggregate counts. Return tasks as an array of one or two unique eligible IDs only. " +
		string(input)
	payload := map[string]any{
		"messages":        []any{map[string]any{"role": "user", "content": []any{map[string]string{"text": prompt}}}},
		"inferenceConfig": map[string]int{"maxTokens": 96},
		"outputConfig": map[string]any{"textFormat": map[string]any{
			"type":      "json_schema",
			"structure": map[string]any{"jsonSchema": map[string]string{"name": "report_checks", "schema": choiceSchema}},
		}},
	}
	// Sonnet 5.5 defaults to adaptive thinking. Keep this tool-free reply within its JSON budget.
	if b.betweenTools {
		payload["additionalModelRequestFields"] = map[string]any{"thinking": map[string]string{"type": "between_tools"}}
	}
	body, _ := json.Marshal(payload)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, b.url, bytes.NewReader(body))
	if err != nil {
		return nil, unavailable
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+b.key)
	res, err := b.client.Do(req)
	if err != nil {
		return nil, unavailable
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil, unavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 16385))
	var envelope struct {
		Output struct {
			Message struct{ Content []struct{ Text string } }
		}
		StopReason string
	}
	if err != nil || len(data) > 16384 || json.Unmarshal(data, &envelope) != nil ||
		envelope.StopReason != "end_turn" || len(envelope.Output.Message.Content) != 1 {
		return nil, unavailable
	}
	// Read exactly one member. A map would silently accept duplicate task keys.
	d := json.NewDecoder(strings.NewReader(envelope.Output.Message.Content[0].Text))
	start, err := d.Token()
	if err != nil || start != json.Delim('{') {
		return nil, unavailable
	}
	key, err := d.Token()
	var ids []string
	if err != nil || key != "tasks" || d.Decode(&ids) != nil || len(ids) < 1 || len(ids) > 2 {
		return nil, unavailable
	}
	end, err := d.Token()
	if err != nil || end != json.Delim('}') || d.Decode(new(any)) != io.EOF {
		return nil, unavailable
	}
	for i, id := range ids {
		if !slices.Contains(choices, id) || slices.Contains(ids[:i], id) {
			return nil, unavailable
		}
	}
	return ids, nil
}

type adviceResult struct {
	Start int64    `json:"start"`
	Tasks []string `json:"tasks"`
}

type adviceEntry struct {
	scope     string
	result    adviceResult
	attempted time.Time
	counts    reportCounts
}

func configuredAdvice(db *sql.DB) http.HandlerFunc {
	if os.Getenv("DRIVE_ADVICE") != "1" {
		return nil
	}
	secret, err := os.ReadFile("/run/secrets/bedrock-key")
	if err != nil {
		return nil
	}
	b := newBedrock(os.Getenv("BEDROCK_REGION"), os.Getenv("BEDROCK_MODEL"), string(bytes.TrimSpace(secret)))
	if b == nil {
		return nil
	}
	return adviceHandler(func(ctx context.Context, period, scope string) (int64, reportCounts, error) {
		var start int64
		var r reportCounts
		err := db.QueryRowContext(ctx, reportQuery, period, scope).Scan(&start, &r.Trips, &r.Measured, &r.Consumption, &r.Charges, &r.Priced, &r.Paired, &r.Range)
		return start, r, err
	}, b.recommend)
}

// The only cache keys are the three allowed periods. Bound retries even when the provider is unavailable.
func adviceHandler(read func(context.Context, string, string) (int64, reportCounts, error),
	suggest func(context.Context, reportCounts) ([]string, error)) http.HandlerFunc {
	var lock sync.Mutex
	entries := make(map[string]adviceEntry)
	return func(w http.ResponseWriter, r *http.Request) {
		period := r.Header.Get("X-Drive-Report")
		scopes := r.Header.Values("X-Drive-Scope")
		if len(scopes) != 1 || !hexSecret.MatchString(scopes[0]) ||
			(period != "week" && period != "month" && period != "year") {
			w.WriteHeader(400)
			return
		}
		if !lock.TryLock() {
			w.WriteHeader(429)
			return
		}
		defer lock.Unlock()
		start, counts, err := read(r.Context(), period, scopes[0])
		if err != nil || start <= 0 || len(counts.choices()) == 0 {
			w.WriteHeader(503)
			return
		}
		entry := entries[period]
		if entry.scope != scopes[0] || entry.result.Start != start || entry.counts != counts || len(entry.result.Tasks) == 0 {
			if time.Since(entry.attempted) < time.Hour {
				w.WriteHeader(429)
				return
			}
			entry = adviceEntry{scope: scopes[0], attempted: time.Now(), counts: counts, result: adviceResult{Start: start}}
			entries[period] = entry
			tasks, err := suggest(r.Context(), counts)
			if err != nil {
				w.WriteHeader(503)
				return
			}
			entry.result.Tasks = tasks
			entries[period] = entry
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(entry.result)
	}
}
