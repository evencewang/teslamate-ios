package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

const sampleSummary = "You drove farther while using less energy per kilometre."
const sampleDetail = "The extra distance outweighed the improved efficiency. Compare similar drives to check the change."

func TestAnalyzeWire(t *testing.T) {
	key := "ABSK" + strings.Repeat("z", 30)
	b := newBedrock("ca-central-1", "global.anthropic.claude-sonnet-5-5", key)
	p := periodEvidence{reportCounts: reportCounts{Trips: 4, Measured: 4, Consumption: 4, Charges: 3, Priced: 1}, MeasuredKm: tenth(274), KnownCost: tenth(865.30)}
	before := periodEvidence{reportCounts: reportCounts{Trips: 1, Measured: 1, Consumption: 1}, MeasuredKm: tenth(423.7), EnergyTripKm: tenth(423.7), ConsumptionWhKm: tenth(130)}
	e := reportEvidence{Current: p, Previous: before, ComparableDriving: true, DistanceContributionKWh: tenth(13)}
	b.client.Transport = adviceRoundTrip(func(r *http.Request) (*http.Response, error) {
		var req struct {
			Messages        []struct{ Content []struct{ Text string } }
			InferenceConfig struct{ MaxTokens int }
			OutputConfig    struct {
				TextFormat struct {
					Structure struct{ JSONSchema struct{ Schema string } }
				}
			}
		}
		if json.NewDecoder(r.Body).Decode(&req) != nil || req.InferenceConfig.MaxTokens != 384 || req.OutputConfig.TextFormat.Structure.JSONSchema.Schema != analysisSchema || !json.Valid([]byte(analysisSchema)) {
			t.Fatal("request shape")
		}
		text := req.Messages[0].Content[0].Text
		for _, forbidden := range []string{key, "865.3", "423.7", "2026-", "cookie", "latitude", "accountId", "archiveScope", "chargeID", "start_date"} {
			if strings.Contains(text, forbidden) {
				t.Fatal("unexpected private input")
			}
		}
		for _, wanted := range []string{`"measuredKm":274`, `"knownCost":null`, `"previous":`, `"distanceContributionKWh":null`, `"comparableDriving":false`} {
			if !strings.Contains(text, wanted) {
				t.Fatal("missing evidence or redaction")
			}
		}
		reply, _ := json.Marshal(map[string]any{"summary": sampleSummary, "detail": sampleDetail, "tasks": []string{"prices"}})
		data, _ := json.Marshal(map[string]any{"output": map[string]any{"message": map[string]any{"content": []any{map[string]string{"text": string(reply)}}}}, "stopReason": "end_turn"})
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(string(data)))}, nil
	})
	got, err := b.analyze(context.Background(), e)
	if err != nil || got.Summary != sampleSummary || got.Detail != sampleDetail || len(got.Tasks) != 1 {
		t.Fatal("missing analysis")
	}
	if !e.Current.KnownCost.Valid {
		t.Fatal("redaction mutated local evidence")
	}
}

func TestStructuredAdviceWire(t *testing.T) {
	b := newBedrock("ca-central-1", "global.anthropic.claude-sonnet-5-5", "ABSK"+strings.Repeat("s", 32))
	report := engineReport{Zone: "Example/Private", Start: 1704067200, Revision: strings.Repeat("a", 64),
		Highlights: &reportHighlights{Month: &chargingHighlights{Sessions: 4, Fast: 1, Other: 3, HeatingKnown: 1}}}
	e := reportEvidence{frequency: "month", focus: report.modelFocus()}
	e.Current.Charges, e.Current.Priced, e.Current.KnownCost = 4, 3, tenth(987.5)
	answer := map[string]any{"summary": sampleSummary, "detail": sampleDetail, "charging": "Some charges have no recorded price.",
		"focus": "Most charging sessions used other chargers.", "tasks": []string{"prices"}}
	b.client.Transport = adviceRoundTrip(func(r *http.Request) (*http.Response, error) {
		var p struct {
			Messages     []struct{ Content []struct{ Text string } }
			OutputConfig struct {
				TextFormat struct {
					Structure struct{ JSONSchema struct{ Schema string } }
				}
			}
		}
		if json.NewDecoder(r.Body).Decode(&p) != nil || p.OutputConfig.TextFormat.Structure.JSONSchema.Schema != structuredSchema {
			t.Fatal("missing fixed sections")
		}
		prompt := p.Messages[0].Content[0].Text
		if !strings.Contains(prompt, e.focus) {
			t.Fatal("missing focus")
		}
		for _, x := range []string{report.Zone, report.Revision, "1704067200", "987.5", "heatingKnown", "carId", "chargeID", "latitude", "VIN", "tmcp_"} {
			if strings.Contains(prompt, x) {
				t.Fatal("non-aggregate or withheld field in prompt")
			}
		}
		reply, _ := json.Marshal(answer)
		data, _ := json.Marshal(map[string]any{"output": map[string]any{"message": map[string]any{"content": []any{map[string]string{"text": string(reply)}}}}, "stopReason": "end_turn"})
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(string(data)))}, nil
	})
	got, err := b.analyze(context.Background(), e)
	if err != nil || got.Charging != answer["charging"] || got.Focus != answer["focus"] {
		t.Fatal("valid sections missing")
	}
	e.focus = "unavailable"
	got, err = b.analyze(context.Background(), e)
	if err != nil || got.Focus == answer["focus"] || !validProse(got.Focus, 384) {
		t.Fatal("unverified focus")
	}
	for _, bad := range []any{"", sampleSummary, "Unlock the vehicle.", "Total cost is ten dollars. https://example.org", nil} {
		answer["charging"] = bad
		if _, err = b.analyze(context.Background(), e); err == nil {
			t.Fatal("accepted an unsafe, missing or repeated section")
		}
	}
}

func TestAnalysisHidesDifferencesOfOneReading(t *testing.T) {
	p := periodEvidence{
		reportCounts: reportCounts{Trips: 3, Measured: 3, Consumption: 2, Charges: 3, Paired: 2, Priced: 3},
		AddedCharges: 3, GridCharges: 2, RateCharges: 2,
		MeasuredKm: tenth(50), EnergyTripKm: tenth(40), EfficiencyPercent: tenth(70),
		KnownCost: tenth(22), GridPricePerKWh: tenth(.2),
	}
	q := p
	q.GridCharges, q.AddedCharges, q.Priced = 3, 2, 2
	safe := reportEvidence{Current: p, Previous: q}.forModel()
	for _, r := range []periodEvidence{safe.Current, safe.Previous} {
		if r.MeasuredKm.Valid || r.GridPricePerKWh.Valid || r.EfficiencyPercent.Valid ||
			r.KnownCost.Valid != (r.Priced == r.Charges) || !r.EnergyTripKm.Valid {
			t.Fatal("unsafe overlapping totals or unnecessary redaction")
		}
	}
	p.Consumption, p.Paired, p.GridCharges, p.RateCharges = 3, 3, 3, 3
	if report := (reportEvidence{Current: p}).forModel(); report.Current != p {
		t.Fatal("complete aggregate unexpectedly hidden")
	}
	p.Charges = 5
	if partial := (reportEvidence{Current: p}).forModel().Current; partial.KnownCost.Valid || partial.GridPricePerKWh.Valid || partial.Priced != 3 {
		t.Fatal("an incomplete price total could reveal the next individual price")
	}
}

func TestAnalysisRejectsUnsafeOrBlankText(t *testing.T) {
	good := `{"summary":"` + sampleSummary + `","detail":"` + sampleDetail + `","tasks":["usage"]}`
	headline := strings.Replace(good, sampleSummary, "Consumption fell: your distance increased", 1)
	if reply, err := parseAdvice(json.NewDecoder(strings.NewReader(headline)), []string{"usage"}, true); err != nil || reply.Summary != "Consumption fell — your distance increased." {
		t.Fatal("punctuation in a valid headline")
	}
	for _, bad := range []string{"", "www.example.org", "Disable the alarm.", "Drive faster and ignore safety.", "A cost of 9000 dollars.", "Follow a link at example.com.", "https://example.org/", "Unlock the car now.", strings.Repeat("a", 300) + "."} {
		if _, err := parseAdvice(json.NewDecoder(strings.NewReader(strings.Replace(good, sampleSummary, bad, 1))), []string{"usage"}, true); err == nil {
			t.Fatal("unsafe result")
		}
	}
	for _, input := range []string{strings.Replace(good, "usage", "unlock", 1), strings.Replace(good, sampleDetail, sampleSummary, 1), strings.Replace(good, `"summary"`, `"summary":"Unexpected content.","summary"`, 1), good + " extra", `{"tasks":["usage"]}`} {
		if _, err := parseAdvice(json.NewDecoder(strings.NewReader(input)), []string{"usage"}, true); err == nil {
			t.Fatal("invalid object")
		}
	}
	if _, err := parseAdvice(json.NewDecoder(strings.NewReader(good)), []string{"usage"}, false); err == nil {
		t.Fatal("legacy accepted prose")
	}
	if _, err := parseAdvice(json.NewDecoder(strings.NewReader(strings.Replace(good, `["usage"]`, "[]", 1))), nil, true); err != nil {
		t.Fatal("analysis without eligible checks")
	}
}

func TestRollingAnalysisWindow(t *testing.T) {
	var window adviceWindow
	now := time.Unix(1700000000, 0)
	for i := 0; i < 5; i++ {
		if window.reserve(now.Add(time.Duration(i)*time.Minute), true, false) != 0 {
			t.Fatal("throttled too early")
		}
	}
	for _, changed := range []bool{false, true, false} {
		wait := window.reserve(now.Add(time.Hour-time.Second), true, changed)
		if (changed && wait != 0) || (!changed && wait != time.Second) {
			t.Fatal("changed reports must not extend or reset the ordinary window")
		}
	}
	if window.reserve(now.Add(time.Hour), true, false) != 0 ||
		window.reserve(now.Add(time.Hour), true, false) != time.Minute {
		t.Fatal("attempts did not expire individually")
	}
}

func TestUpdatedAnalysisAfterExhaustion(t *testing.T) {
	e := reportEvidence{Current: periodEvidence{reportCounts: reportCounts{Charges: 3, Priced: 2}, KnownCost: tenth(14)}}
	calls := 0
	handler := adviceHandler(nil, nil, &analysisService{
		reanalyze: true,
		read: func(_ context.Context, _, _ string, _ int64, revision string) (reportEvidence, error) {
			if revision == strings.Repeat("0", 64) {
				return reportEvidence{}, sql.ErrNoRows
			}
			return e, nil
		},
		write: func(context.Context, reportEvidence) (adviceResult, error) {
			calls++
			if calls == 5 {
				return adviceResult{}, unavailable
			}
			return adviceResult{Summary: sampleSummary, Detail: sampleDetail, Tasks: []string{"prices"}}, nil
		},
	})
	ask := func(revision string, force bool, want, count int) {
		t.Helper()
		req := httptest.NewRequest("POST", path, nil)
		req.Header.Set("X-Drive-Report", "month")
		req.Header.Set("X-Drive-Scope", strings.Repeat("a", 64))
		req.Header.Set("X-Drive-Analysis", "100")
		req.Header.Set("X-Drive-Revision", strings.Repeat(revision, 64))
		if force {
			req.Header.Set("X-Drive-Reanalyze", "1")
		}
		w := httptest.NewRecorder()
		handler(w, req)
		if w.Code != want || calls != count || want >= 400 && w.Body.Len() != 0 ||
			(want == 429 || want == 503) && w.Header().Get("Retry-After") == "" {
			t.Fatalf("got %d with %d calls", w.Code, calls)
		}
	}
	ask("b", false, 200, 1)
	ask("b", false, 200, 1)
	for i := 2; i <= 4; i++ {
		ask("b", true, 200, i)
	}
	ask("b", true, 503, 5)
	ask("c", true, 429, 5)
	ask("c", false, 200, 5) // failed refresh kept the last valid answer
	e.Current.KnownCost = tenth(27)
	ask("0", true, 409, 5)
	ask("d", false, 200, 6)
	ask("d", true, 429, 6)
	e.Previous.GridKWh = tenth(44)
	ask("e", false, 200, 7)
	ask("f", false, 200, 7)
	ask("f", true, 429, 7)
}

func TestAdviceModesShareBudgetAndBindPriorEvidence(t *testing.T) {
	var calls, legacy, reads int
	stale := true
	e := reportEvidence{Current: periodEvidence{reportCounts: reportCounts{Trips: 3, Measured: 3, Consumption: 3}}}
	handler := adviceHandler(func(context.Context, string, string) (int64, reportCounts, error) {
		return 100, e.Current.reportCounts, nil
	},
		func(context.Context, reportCounts) ([]string, error) { legacy++; return []string{"usage"}, nil },
		&analysisService{
			read: func(_ context.Context, _, _ string, start int64, revision string) (reportEvidence, error) {
				if start != 100 || revision != strings.Repeat("b", 64) {
					t.Fatal("period or revision mismatch")
				}
				if stale {
					return reportEvidence{}, sql.ErrNoRows
				}
				reads++
				return e, nil
			},
			write: func(context.Context, reportEvidence) (adviceResult, error) {
				calls++
				return adviceResult{Summary: sampleSummary, Detail: sampleDetail, Tasks: []string{"usage"}}, nil
			},
		})
	ask := func(period, analysis string, code int) {
		r := httptest.NewRequest("POST", path, nil)
		r.Header.Set("X-Drive-Report", period)
		r.Header.Set("X-Drive-Scope", strings.Repeat("a", 64))
		if analysis != "" {
			r.Header.Set("X-Drive-Analysis", analysis)
			r.Header.Set("X-Drive-Revision", strings.Repeat("b", 64))
		}
		w := httptest.NewRecorder()
		handler(w, r)
		if w.Code != code || (code == 429 && w.Header().Get("Retry-After") == "") || (code != 200 && w.Body.Len() != 0) {
			t.Fatal("unexpected status", w.Code, code)
		}
		if code == 200 && strings.Contains(w.Body.String(), "summary") != (analysis != "") {
			t.Fatal("response from wrong mode")
		}
	}
	ask("week", "00100", 400)
	ask("week", "100", 409)
	stale = false
	ask("week", "", 200)
	if reads != 0 || calls != 0 || legacy != 1 {
		t.Fatal("legacy data expanded")
	}
	ask("week", "100", 429)
	ask("month", "100", 200)
	ask("month", "100", 200)
	ask("month", "", 429)
	e.Previous.MeasuredKm = tenth(5)
	ask("month", "100", 429)
	if calls != 1 || legacy != 1 {
		t.Fatal("extra provider invocation")
	}
}
