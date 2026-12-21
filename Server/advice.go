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
	"strconv"
	"strings"
	"sync"
	"time"
)

// Legacy prioritization sends only these counts and eligible task names.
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

func (b *bedrock) converse(ctx context.Context, prompt, name, schema string, budget int) (*json.Decoder, error) {
	payload := map[string]any{
		"messages":        []any{map[string]any{"role": "user", "content": []any{map[string]string{"text": prompt}}}},
		"inferenceConfig": map[string]int{"maxTokens": budget},
		"outputConfig": map[string]any{"textFormat": map[string]any{
			"type":      "json_schema",
			"structure": map[string]any{"jsonSchema": map[string]string{"name": name, "schema": schema}},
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
	return json.NewDecoder(strings.NewReader(envelope.Output.Message.Content[0].Text)), nil
}

const checkDescriptions = "prices: review unpriced sessions, distance: review missing km, coverage: check missing energy, " +
	"usage: compare driving consumption, charging: compare grid to battery, range: review projected full range. "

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
		checkDescriptions +
		"Prioritize material data gaps. Use only these aggregate counts. Return tasks as an array of one or two unique eligible IDs only. " +
		string(input)
	d, err := b.converse(ctx, prompt, "report_checks", choiceSchema, 96)
	if err != nil {
		return nil, err
	}
	result, err := parseAdvice(d, choices, false)
	return result.Tasks, err
}

type adviceResult struct {
	Start    int64         `json:"start"`
	Tasks    []string      `json:"tasks"`
	Summary  string        `json:"summary,omitempty"`
	Detail   string        `json:"detail,omitempty"`
	Charging string        `json:"charging,omitempty"`
	Focus    string        `json:"focus,omitempty"`
	Report   *engineReport `json:"report,omitempty"`
}

type adviceInput struct {
	reportRevision string
	start          int64
	scope          string
	counts         reportCounts
	evidence       reportEvidence
	written        bool
}

func (r reportEvidence) changed(next reportEvidence) bool {
	// Losing or regaining optional readings alone cannot unlock an extra paid call.
	if r.focus == "unavailable" || next.focus == "unavailable" {
		r.focus = next.focus
	}
	return r != next
}

type adviceEntry struct {
	input  adviceInput
	result adviceResult
}

// The two modes share a rolling budget, but a legacy request cannot evict
// the last verified evidence or turn an unchanged report into a free retry.
type adviceWindow struct {
	legacy, written, sections adviceEntry
	attempts                  [5]time.Time
	// The MCP engine is bound to a single car. Only verified non-empty periods enter here.
	dated map[int64]reportEvidence
}

func (window *adviceWindow) reserve(now time.Time, expanded, changed bool) time.Duration {
	slots := window.attempts[:1]
	if expanded {
		slots = window.attempts[:]
	}
	if remaining := slots[0].Add(time.Hour).Sub(now); remaining > 0 {
		if expanded && changed {
			return 0
		}
		return remaining
	}
	copy(slots, slots[1:])
	slots[len(slots)-1] = now
	return 0
}

func configuredAdvice(db *sql.DB, written, reanalyze bool, engine *consumptionEngine, library *reportLibrary) http.HandlerFunc {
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
	var analysis *analysisService
	if written {
		analysis = &analysisService{
			reanalyze: reanalyze,
			engine:    engine,
			library:   library,
			read: func(ctx context.Context, period, scope string, start int64, revision string) (reportEvidence, error) {
				return readEvidence(ctx, db, period, scope, start, revision)
			},
			write: b.analyze,
		}
	}
	return adviceHandler(func(ctx context.Context, period, scope string) (int64, reportCounts, error) {
		var start int64
		var r reportCounts
		err := db.QueryRowContext(ctx, reportQuery, period, scope).Scan(&start, &r.Trips, &r.Measured, &r.Consumption, &r.Charges, &r.Priced, &r.Paired, &r.Range)
		return start, r, err
	}, b.recommend, analysis)
}

// Both generations share one provider budget per period.
func adviceHandler(read func(context.Context, string, string) (int64, reportCounts, error),
	suggest func(context.Context, reportCounts) ([]string, error), analysis *analysisService) http.HandlerFunc {
	var lock sync.Mutex
	windows := make(map[string]*adviceWindow)
	expanded := analysis != nil && analysis.reanalyze
	return func(w http.ResponseWriter, r *http.Request) {
		period := r.Header.Get("X-Drive-Report")
		scopes := r.Header.Values("X-Drive-Scope")
		starts := r.Header.Values("X-Drive-Analysis")
		revisions := r.Header.Values("X-Drive-Revision")
		if len(scopes) != 1 || !hexSecret.MatchString(scopes[0]) || len(starts) != len(revisions) ||
			(period != "week" && period != "month" && period != "year") {
			w.WriteHeader(400)
			return
		}
		input := adviceInput{scope: scopes[0], written: len(starts) > 0}
		if input.written {
			start, err := strconv.ParseInt(starts[0], 10, 64)
			if analysis == nil || len(starts) != 1 || !hexSecret.MatchString(revisions[0]) || err != nil || start <= 0 || strconv.FormatInt(start, 10) != starts[0] {
				w.WriteHeader(400)
				return
			}
			input.start = start
		}
		if !lock.TryLock() {
			w.Header().Set("Retry-After", "5")
			w.WriteHeader(429)
			return
		}
		defer lock.Unlock()
		var err error
		var report *engineReport
		var baseline reportEvidence
		var library *reportLibrary
		mode := r.Header.Get("X-Drive-Consumption")
		if mode == "saved" && (!input.written || analysis.engine == nil || analysis.library == nil) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		structured := mode == "1" || mode == "saved"
		latest := true
		if input.written {
			if analysis.engine != nil {
				library = analysis.library
				if library != nil && library.scope != input.scope {
					w.WriteHeader(http.StatusConflict)
					return
				}
				// Only the structured, owner-scoped library supports earlier completed periods.
				latest = mode != "saved"
				value, loadErr := analysis.engine.load(r.Context(), period, input.scope, input.start, revisions[0], latest)
				if loadErr != nil {
					reportError(w, loadErr)
					return
				}
				report = &value
				// A format switch must never count as a correction or expose focus to older clients.
				baseline = value.Evidence
				baseline.focus = value.modelFocus()
				input.evidence = value.Evidence
				if structured {
					input.evidence.frequency = period
					input.evidence.focus = baseline.focus
					input.reportRevision = value.Revision
				}
			} else {
				input.evidence, err = analysis.read(r.Context(), period, input.scope, input.start, revisions[0])
			}
			if errors.Is(err, sql.ErrNoRows) {
				w.WriteHeader(409)
				return
			}
			input.counts = input.evidence.Current.reportCounts
		} else {
			input.start, input.counts, err = read(r.Context(), period, input.scope)
		}
		if err != nil || input.start <= 0 || input.counts.Trips+input.counts.Charges == 0 ||
			(!input.written && len(input.counts.choices()) == 0) {
			w.WriteHeader(503)
			return
		}
		window := windows[period]
		if window == nil {
			window = &adviceWindow{}
			windows[period] = window
		}
		entry := &window.legacy
		if input.evidence.frequency != "" {
			entry = &window.sections
		} else if input.written {
			entry = &window.written
		}
		force := expanded && input.written && r.Header.Get("X-Drive-Reanalyze") == "1"
		var key, saved string
		var pending *os.File
		var newest int64
		reply := entry.result
		generate := force || entry.input != input || reply.Start == 0
		if library != nil {
			key = analysisKey(report, input)
			page, err := library.page("", key)
			if err != nil || key == "" {
				w.WriteHeader(http.StatusInsufficientStorage)
				return
			}
			generate = force || len(page.Items) == 0
			if generate {
				newest = page.newest
				pending, err = library.prepare()
				if err != nil {
					w.WriteHeader(http.StatusInsufficientStorage)
					return
				}
				defer discardPending(pending)
			} else {
				saved, reply = page.Items[0].ID, page.Items[0].Result
			}
		}
		if generate {
			// Only the database can establish a material change. The archive
			// revision itself also changes for edits outside the report.
			last := entry.input
			changed := input.written && last.scope == input.scope && last.start == input.start && last.evidence.changed(input.evidence)
			if report != nil {
				prior, ok := window.dated[input.start]
				changed = ok && prior.changed(baseline)
			}
			if remaining := window.reserve(time.Now(), expanded, changed); remaining > 0 {
				w.Header().Set("Retry-After", strconv.Itoa(1+int(remaining/time.Second)))
				w.WriteHeader(429)
				return
			}
			if last != input {
				*entry = adviceEntry{input: input}
			}
			if report != nil {
				if window.dated == nil {
					window.dated = make(map[int64]reportEvidence)
				}
				window.dated[input.start] = baseline
			}
			var result adviceResult
			if input.written {
				result, err = analysis.write(r.Context(), input.evidence)
			} else {
				result.Tasks, err = suggest(r.Context(), input.counts)
			}
			if err != nil {
				if remaining := time.Hour - time.Since(window.attempts[0]); remaining > 0 {
					w.Header().Set("Retry-After", strconv.Itoa(1+int(remaining/time.Second)))
				}
				w.WriteHeader(503)
				return
			}
			result.Start = input.start
			reply = result
		}
		if report != nil {
			// Reject a price or history change that landed while Sonnet was running.
			if _, err := analysis.engine.read(r.Context(), period, input.scope, input.start, revisions[0], latest); err != nil {
				reportError(w, err)
				return
			}
			reply.Report = report
			if library != nil {
				if generate {
					saved, err = library.save(pending, newest, key, reply)
					if err != nil {
						w.WriteHeader(http.StatusInsufficientStorage)
						return
					}
				}
				w.Header().Set("X-Drive-Saved", saved)
			}
			if !structured {
				// Earlier mobile versions accept only the small summary response.
				reply.Charging, reply.Focus, reply.Report = "", "", nil
			}
		}
		*entry = adviceEntry{input: input, result: reply}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(reply)
	}
}
