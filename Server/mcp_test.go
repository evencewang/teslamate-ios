package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"reflect"
	"strings"
	"testing"
	"time"
)

// Synthetic March fixture from TeslaMate MCP's consumption tests. The reporting key uses the configured range.
const mcpFixture = `{
  "version":"consumption-v1","revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "frequency":"month","timeZone":"America/Halifax","range":"rated","rangeSource":"settings.preferred_range",
  "attribution":"end_date","basis":"private source text",
  "current":{
    "start":"2024-03-01T04:00:00Z","end":"2024-04-01T03:00:00Z","partial":false,
    "trips":2,"measured":2,"consumption":2,"measuredKm":80,"energyTripKm":80,
    "estimatedDrivingKWh":12,"consumptionWhKm":150,
    "charges":3,"addedCharges":3,"gridCharges":3,"priced":2,"paired":2,"rateCharges":2,"rangeCharges":2,
    "addedKWh":32,"gridKWh":42,"efficiencyPercent":72.5,"knownCost":"7.50","gridPricePerKWh":"0.1875",
    "coverage":{"time":"complete","distance":"complete","drivingEnergy":"complete",
      "added":"complete","grid":"complete","cost":"partial","chargeEfficiency":"partial","gridPrice":"partial",
      "invalidCosts":0,"aboveInput":1}
  },
  "previous":{
    "start":"2024-02-01T04:00:00Z","end":"2024-03-01T04:00:00Z","partial":false,
    "trips":1,"measured":1,"consumption":1,"measuredKm":50,"energyTripKm":50,
    "estimatedDrivingKWh":10,"consumptionWhKm":200,
    "charges":1,"addedCharges":1,"gridCharges":1,"priced":0,"paired":1,"rateCharges":0,"rangeCharges":1,
    "addedKWh":4,"gridKWh":5,"efficiencyPercent":80,"knownCost":null,"gridPricePerKWh":null,
    "coverage":{"time":"complete","distance":"complete","drivingEnergy":"complete",
      "added":"complete","grid":"complete","cost":"missing","chargeEfficiency":"complete","gridPrice":"missing",
      "invalidCosts":0,"aboveInput":0}
  },
  "comparableDriving":true,"consumptionChangePercent":-25,"energyChangeKWh":2,
  "distanceContributionKWh":6,"rateContributionKWh":-4
}`

func mcpMonth() (time.Time, time.Time, time.Time) {
	return time.Date(2024, 2, 1, 4, 0, 0, 0, time.UTC),
		time.Date(2024, 3, 1, 4, 0, 0, 0, time.UTC),
		time.Date(2024, 4, 1, 3, 0, 0, 0, time.UTC)
}

func mcpResponse(status int, media, body string) *http.Response {
	h := http.Header{}
	h.Set("Content-Type", media)
	return &http.Response{StatusCode: status, Header: h, Body: io.NopCloser(strings.NewReader(body))}
}

func TestMCPReportTransport(t *testing.T) {
	token := "tmcp_owner-test." + strings.Repeat("S", 43)
	for _, host := range []string{"", "https://mcp.invalid", "mcp.invalid:443", "mcp.invalid/x", "a@mcp.invalid",
		"mcp.invalid?test", "127.0.0.1", "localhost", "-a.invalid", "a-.invalid", "a..invalid", strings.Repeat("a", 64) + ".invalid"} {
		if newReportClient(host, token) != nil {
			t.Fatal("accepted an invalid report host")
		}
	}
	for _, bad := range []string{"", "wrong", token[:len(token)-1], token + "\n", token + "a", strings.Replace(token, "owner", "OWNER", 1)} {
		if newReportClient("mcp.invalid", bad) != nil {
			t.Fatal("accepted an invalid token")
		}
	}
	c := newReportClient("mcp.invalid", token)
	if c == nil || c.client.Jar != nil || c.client.Transport.(*http.Transport).Proxy != nil ||
		c.client.Timeout <= 0 || c.client.Timeout > 7*time.Second {
		t.Fatal("invalid transport configuration")
	}
	before, start, end := mcpMonth()
	calls := 0
	c.client.Transport = adviceRoundTrip(func(req *http.Request) (*http.Response, error) {
		calls++
		if req.Method != "POST" || req.URL.String() != "https://mcp.invalid/mcp" ||
			req.Header.Get("Authorization") != "Bearer "+token || req.Header.Get("Content-Type") != "application/json" ||
			req.Header.Get("Accept") != "application/json, text/event-stream" || req.Header.Get("MCP-Protocol-Version") != "2026-07-28" ||
			req.Header.Get("Mcp-Method") != "tools/call" || req.Header.Get("Mcp-Name") != "consumption_report" ||
			req.Header.Get("Cookie") != "" || req.Header.Get("Mcp-Session-Id") != "" {
			t.Fatal("unexpected report destination or headers")
		}
		var got, want any
		expected := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{
			"name":"consumption_report","arguments":{"carId":31,"frequency":"month","timeZone":"America/Halifax",
			"asOf":"2024-04-01T03:00:00Z","includeHighlights":true},"_meta":{
			"io.modelcontextprotocol/protocolVersion":"2026-07-28",
			"io.modelcontextprotocol/clientInfo":{"name":"atrium-drive","version":"1"},
			"io.modelcontextprotocol/clientCapabilities":{}}}}`
		if json.NewDecoder(req.Body).Decode(&got) != nil || json.Unmarshal([]byte(expected), &want) != nil || !reflect.DeepEqual(got, want) {
			t.Fatal("unexpected report request")
		}
		body := `{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","_meta":{},"content":[{"type":"text","text":"ignored secret"}],"structuredContent":` + mcpFixture + `}}`
		return mcpResponse(200, "application/json; charset=utf-8", body), nil
	})
	for _, bad := range []struct {
		car          int
		period, zone string
	}{{0, "month", "UTC"}, {32768, "month", "UTC"}, {31, "day", "UTC"}, {31, "month", "UTC+4"}} {
		if _, err := c.fetch(t.Context(), bad.car, bad.period, bad.zone, before, start, end); err != unavailable {
			t.Fatal("accepted invalid selection")
		}
	}
	report, err := c.fetch(t.Context(), 31, "month", "America/Halifax", before, start, end)
	p := report.Evidence.Current
	if err != nil || calls != 1 || report.PreviousStart != before.Unix() || report.Start != start.Unix() || report.End != end.Unix() ||
		report.AboveInput != 1 || report.InvalidCosts != 0 || p.Paired != 2 || p.Consumption != 2 ||
		p.EfficiencyPercent != tenth(72.5) || p.KnownCost != tenth(7.5) || p.GridPricePerKWh.Float64 != 0.1875 ||
		report.Evidence.Previous.KnownCost.Valid || report.Evidence.DistanceContributionKWh != tenth(6) ||
		report.Evidence.RateContributionKWh != tenth(-4) || report.Highlights != nil {
		t.Fatal("wrong projection of the matched period evidence")
	}
	data, err := json.Marshal(report)
	var fields map[string]json.RawMessage
	if err != nil || json.Unmarshal(data, &fields) != nil || len(fields) != 11 {
		t.Fatal("unexpected app projection")
	}
	for _, name := range []string{"version", "revision", "frequency", "zone", "range", "previousStart", "start", "end", "evidence", "aboveInput", "invalidCosts"} {
		if fields[name] == nil {
			t.Fatalf("missing %s", name)
		}
	}
	for _, forbidden := range []string{"private source", "ignored secret", "tmcp_", "carId", "timeZone", "rangeSource", "2024-"} {
		if strings.Contains(string(data), forbidden) {
			t.Fatal("unwanted MCP content in app response")
		}
	}
}

func TestMCPReportFailures(t *testing.T) {
	c := newReportClient("mcp.invalid", "tmcp_test."+strings.Repeat("D", 43))
	before, start, end := mcpMonth()
	good := `{"jsonrpc":"2.0","id":1,"result":{"structuredContent":` + mcpFixture + `}}`
	for _, tc := range []struct {
		status int
		body   string
	}{
		{200, `{"jsonrpc":"2.0","id":1,"error":{"message":"private"}}`},
		{200, strings.Replace(good, `"result":{`, `"result":{"isError":true,`, 1)},
		{200, strings.Replace(good, `"id":1`, `"id":2`, 1)},
		{200, strings.Replace(good, `"id":1`, `"id":1,"id":1`, 1)},
		{200, strings.Replace(good, `"structuredContent"`, `"content"`, 1)},
		{200, strings.Replace(good, `"structuredContent"`, `"resultType":"input_required","structuredContent"`, 1)},
		{200, good + "{}"}, {200, good + strings.Repeat(" ", maxReportResponse)}, {200, "session"}, {200, "html"},
		{302, good}, {401, good}, {429, good}, {503, good}, {0, ""},
	} {
		calls := 0
		c.client.Transport = adviceRoundTrip(func(req *http.Request) (*http.Response, error) {
			calls++
			if tc.status == 0 {
				return nil, context.DeadlineExceeded
			}
			res := mcpResponse(tc.status, "application/json", tc.body)
			switch tc.body {
			case "session":
				res = mcpResponse(200, "application/json", good)
				res.Header.Set("Mcp-Session-Id", "private")
			case "html":
				res = mcpResponse(200, "text/html", good)
			}
			if tc.status == 302 {
				res.Header.Set("Location", "https://elsewhere.invalid/")
			}
			return res, nil
		})
		if report, err := c.fetch(t.Context(), 31, "month", "America/Halifax", before, start, end); err != unavailable ||
			calls != 1 || report.Version != "" {
			t.Fatal("failed request leaked data or followed a redirect")
		}
	}
}

func TestMCPReportValidation(t *testing.T) {
	before, start, end := mcpMonth()
	decode := func(s string) (engineReport, error) {
		return decodeEngineReport(json.RawMessage(s), "month", "America/Halifax", before, start, end)
	}
	for _, bad := range [][2]string{
		{"consumption-v1", "consumption-v2"}, {"aa", "xz"}, {"end_date", "start_date"}, {"month", "week"},
		{"America/Halifax", "UTC"}, {"2024-04-01T03", "2024-04-01T04"}, {"2024-02-01", "2024-02-02"},
		{"rated", "other"}, {"settings.preferred_range", "provided"}, {"settings.preferred_range", "rated_default"},
		{`"partial":false`, `"partial":null`}, {`"trips":2`, `"trips":2,"trips":2`}, {`"trips":2`, `"Trips":2`},
		{`"measured":2`, `"measured":3`}, {`"rangeCharges":2`, `"rangeCharges":-1`}, {`"gridCharges":3`, `"gridCharges":null`},
		{`"consumption":2`, `"consumption":"2"`}, {`"measuredKm":80`, `"measuredKm":70`},
		{`"consumptionWhKm":150`, `"consumptionWhKm":null`}, {`"energyTripKm":80`, `"energyTripKm":80.01`},
		{`"paired":2`, `"paired":3`}, {`"rateCharges":2`, `"rateCharges":3`}, {`"aboveInput":1`, `"aboveInput":2`},
		{`"invalidCosts":0`, `"invalidCosts":1`}, {`"efficiencyPercent":72.5`, `"efficiencyPercent":105`},
		{`"time":"complete"`, `"time":"partial"`}, {`"gridPrice":"partial"`, `"gridPrice":"complete"`},
		{`"cost":"missing"`, `"cost":"none"`}, {`"knownCost":null,`, ""}, {`"7.50"`, `7.5`}, {`"7.50"`, `"NaN"`},
		{`"0.1875"`, `"0.18"`}, {`"0.1875"`, `"1e+2"`}, {`"7.50"`, `null`}, {`"knownCost":null`, `"knownCost":"0.00"`},
		{`"comparableDriving":true`, `"comparableDriving":false`}, {`"energyChangeKWh":2`, `"energyChangeKWh":null`},
		{`"rateContributionKWh":-4`, `"rateContributionKWh":4`}, {`"estimatedDrivingKWh":12`, `"estimatedDrivingKWh":100`},
		{`"current":`, `"location":"private","current":`}, {`"current":`, `"highlights":[],"current":`},
	} {
		if _, err := decode(strings.Replace(mcpFixture, bad[0], bad[1], 1)); err != unavailable {
			t.Fatalf("accepted malformed %s", bad[0])
		}
	}
	highlighted := strings.NewReplacer(
		`"current":`, `"highlights":{"month":{"sessions":3,"fast":1,"other":1,"unknown":1,"heating":0,"heatingKnown":1}},"current":`,
		`"invalidCosts":0,"aboveInput":1`, `"invalidCosts":1,"aboveInput":1`,
		`"cost":"partial"`, `"cost":"invalid"`, `"energyChangeKWh":2`, `"energyChangeKWh":2.1`,
	).Replace(mcpFixture)
	h, err := decode(highlighted)
	if err != nil || h.Highlights == nil || h.Highlights.Month == nil || h.Highlights.Month.Sessions != 3 ||
		h.InvalidCosts != 1 || h.Evidence.EnergyChangeKWh != tenth(2.1) {
		t.Fatal("lost highlights, invalid costs or independently rounded change")
	}
	incomplete := strings.NewReplacer(
		`"range":"rated"`, `"range":"ideal","highlights":null`,
		`"7.50"`, `"0.00"`, `"0.1875"`, `"0.0000"`,
		`"comparableDriving":true`, `"comparableDriving":false`,
		`"consumptionChangePercent":-25`, `"consumptionChangePercent":null`, `"energyChangeKWh":2`, `"energyChangeKWh":null`,
		`"distanceContributionKWh":6`, `"distanceContributionKWh":null`, `"rateContributionKWh":-4`, `"rateContributionKWh":null`,
	).Replace(mcpFixture)
	prefix, previous, _ := strings.Cut(incomplete, `"previous":`)
	incomplete = prefix + `"previous":` + strings.NewReplacer(`"partial":false`, `"partial":true`, `"time":"complete"`, `"time":"partial"`).Replace(previous)
	r, err := decode(incomplete)
	if err != nil || r.Evidence.Current.KnownCost != tenth(0) || r.Evidence.Previous.KnownCost.Valid ||
		r.Evidence.Current.GridPricePerKWh != tenth(0) || r.Evidence.EnergyChangeKWh.Valid || r.Highlights != nil {
		t.Fatal("partial period, zero or unknown cost conflated")
	}
}
