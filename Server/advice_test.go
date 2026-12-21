package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type adviceRoundTrip func(*http.Request) (*http.Response, error)

func (call adviceRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return call(r) }

func TestAdviceTrustBoundary(t *testing.T) {
	key := "ABSK" + strings.Repeat("z", 25)
	if newBedrock("x.com", "x.y", key) != nil || newBedrock("ca-central-1", "a/../info", key) != nil ||
		newBedrock("ca-central-1", "a.b", key+"\nHeader: x") != nil {
		t.Fatal("unsafe configuration")
	}
	b := newBedrock("ca-central-1", "example.model-1:0", key)
	if b == nil {
		t.Fatal("configuration")
	}
	counts := reportCounts{Trips: 8, Measured: 8, Consumption: 7, Charges: 4, Priced: 3, Paired: 2}
	for _, tc := range []struct {
		result string
		status int
		ok     bool
	}{
		{`{"tasks":["prices","coverage"]}`, 200, true},
		{`{"tasks":["usage"]}`, 200, true},
		{`{"tasks":["prices","prices"]}`, 200, false},
		{`{"tasks":["unlock"],"tasks":["usage"]}`, 200, false},
		{`{"tasks":["usage"]} {}`, 200, false},
		{`{"tasks":["usage"]`, 200, false},
		{`{"tasks":["range"]}`, 200, false},
		{`{"tasks":["unlock"]}`, 200, false},
		{`{"tasks":["prices","charging","coverage"]}`, 200, false},
		{`{"tasks":["usage"]} and some advice`, 200, false},
		{`{"tasks":["usage"],"other":["prices"]}`, 200, false},
		{`["usage"]`, 200, false},
		{`{"tasks":[]}`, 200, false},
		{`{"tasks":["usage"], "comment":"text"}`, 200, false},
		{strings.Repeat("a", 17000), 200, false},
		{"", 302, false}, {"", 429, false}, {"", 403, false},
	} {
		calls := 0
		b.client.Transport = adviceRoundTrip(func(r *http.Request) (*http.Response, error) {
			calls++
			if r.URL.String() != "https://bedrock-runtime.ca-central-1.amazonaws.com/model/example.model-1:0/converse" ||
				r.Method != "POST" || r.Header.Get("Authorization") != "Bearer "+key {
				t.Error("wrong destination")
			}
			body, _ := io.ReadAll(r.Body)
			for _, word := range []string{key, "cookie", "address", "latitude", "VIN", "timeZone", "costPerKWh", "tripID", "start_date", "end_date"} {
				if strings.Contains(string(body), word) {
					t.Error("sensitive field")
				}
			}
			var req struct {
				OutputConfig struct {
					TextFormat struct {
						Type      string
						Structure struct{ JSONSchema struct{ Schema string } }
					}
				}
			}
			if !strings.Contains(string(body), "energyTrips") || json.Unmarshal(body, &req) != nil ||
				req.OutputConfig.TextFormat.Type != "json_schema" ||
				req.OutputConfig.TextFormat.Structure.JSONSchema.Schema != choiceSchema ||
				!json.Valid([]byte(choiceSchema)) {
				t.Fatal("missing data or schema")
			}
			data, _ := json.Marshal(map[string]any{"output": map[string]any{"message": map[string]any{
				"content": []any{map[string]string{"text": tc.result}}}}, "stopReason": "end_turn"})
			response := &http.Response{StatusCode: tc.status, Body: io.NopCloser(strings.NewReader(string(data))), Header: make(http.Header)}
			response.Header.Set("Location", "https://example.org/untrusted")
			return response, nil
		})
		_, err := b.recommend(context.Background(), counts)
		if (err == nil) != tc.ok || calls != 1 {
			t.Fatalf("model response handling, status %d", tc.status)
		}
	}
}

func TestReportThinkingUsesOnlySupportedModels(t *testing.T) {
	for _, model := range []string{"global.anthropic.claude-sonnet-5-5", "ca.anthropic.claude-sonnet-5-5", "anthropic.claude-sonnet-5-5", "us.anthropic.claude-sonnet-4-6", "example.model-1:0"} {
		b := newBedrock("ca-central-1", model, "ABSK"+strings.Repeat("t", 25))
		b.client.Transport = adviceRoundTrip(func(r *http.Request) (*http.Response, error) {
			var req struct {
				AdditionalModelRequestFields map[string]map[string]string
				InferenceConfig              struct{ MaxTokens int }
			}
			if json.NewDecoder(r.Body).Decode(&req) != nil || req.InferenceConfig.MaxTokens != 96 {
				t.Fatal("request budget")
			}
			fields := req.AdditionalModelRequestFields
			if strings.Contains(model, "sonnet-5-5") {
				if len(fields) != 1 || fields["thinking"]["type"] != "between_tools" {
					t.Fatal("missing Sonnet 5.5 setting")
				}
			} else if fields != nil {
				t.Fatal("unexpected provider setting")
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"stopReason":"end_turn","output":{"message":{"content":[{"text":"{\"tasks\":[\"prices\"]}"}]}}}`))}, nil
		})
		ids, err := b.recommend(context.Background(), reportCounts{Charges: 2})
		if err != nil || len(ids) != 1 || ids[0] != "prices" {
			t.Fatal("missing validated result")
		}
	}
}

func TestReportRateLimits(t *testing.T) {
	calls := 0
	charges := 2
	scope := strings.Repeat("a", 64)
	handler := adviceHandler(func(_ context.Context, _ string, vehicle string) (int64, reportCounts, error) {
		if vehicle != scope {
			return 0, reportCounts{}, unavailable
		}
		return 1710000000, reportCounts{Charges: charges}, nil
	}, func(context.Context, reportCounts) ([]string, error) {
		calls++
		if calls == 2 {
			return nil, unavailable
		}
		return []string{"prices"}, nil
	}, nil)
	header := []string{scope}
	request := func(key string, want int) {
		r := httptest.NewRequest("POST", path, nil)
		r.Header.Set("X-Drive-Report", key)
		r.Header["X-Drive-Scope"] = header
		w := httptest.NewRecorder()
		handler(w, r)
		if w.Code != want || (want != 200 && w.Body.Len() != 0) {
			t.Errorf("%s returned %d", key, w.Code)
		}
		if want == 200 {
			var ret adviceResult
			if json.Unmarshal(w.Body.Bytes(), &ret) != nil || ret.Start != 1710000000 || len(ret.Tasks) != 1 || ret.Tasks[0] != "prices" {
				t.Error("invalid response")
			}
		}
	}
	request("custom", 400)
	for _, header = range [][]string{nil, {""}, {"demo"}, {scope, scope}} {
		request("week", 400)
	}
	header = []string{strings.Repeat("f", 64)}
	request("week", 503)
	header = []string{scope}
	request("month", 200)
	request("month", 200)
	request("week", 503)
	request("week", 429)
	scope = strings.Repeat("e", 64)
	header = []string{scope}
	request("month", 429)
	charges++
	request("month", 429)
	if calls != 2 {
		t.Errorf("unexpected provider calls: %d", calls)
	}
}
