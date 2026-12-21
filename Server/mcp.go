package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"math"
	"net/http"
	"regexp"
	"strings"
	"time"
)

type engineReport struct {
	Version       string            `json:"version"`
	Revision      string            `json:"revision"`
	Frequency     string            `json:"frequency"`
	Zone          string            `json:"zone"`
	Range         string            `json:"range"`
	PreviousStart int64             `json:"previousStart"`
	Start         int64             `json:"start"`
	End           int64             `json:"end"`
	Evidence      reportEvidence    `json:"evidence"`
	AboveInput    int               `json:"aboveInput"`
	InvalidCosts  int               `json:"invalidCosts"`
	Highlights    *reportHighlights `json:"highlights,omitempty"`
}

type reportClient struct {
	client     *http.Client
	url, token string
}

const reportProtocol = "2026-07-28"
const reportTool = "consumption_report"
const maxReportResponse = 32 * 1024

var reportHost = regexp.MustCompile(`^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$`)
var reportToken = regexp.MustCompile(`^tmcp_[a-z0-9][a-z0-9_-]{0,39}\.[a-zA-Z0-9_-]{43}$`)
var reportZone = regexp.MustCompile(`^(?:UTC|[A-Za-z]+(?:/[A-Za-z0-9_+-]+){1,2})$`)

func newReportClient(host, token string) *reportClient {
	if len(host) > 253 || !reportHost.MatchString(host) || !reportToken.MatchString(token) {
		return nil
	}
	return &reportClient{
		client: &http.Client{
			Timeout:       7 * time.Second,
			Transport:     &http.Transport{DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 16 * 1024},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
		url: "https://" + host + "/mcp", token: token,
	}
}

func (c *reportClient) fetch(ctx context.Context, car int, frequency, zone string, previousStart, start, end time.Time) (engineReport, error) {
	if c == nil || car < 1 || car > 32767 || (frequency != "week" && frequency != "month" && frequency != "year") ||
		len(zone) > 64 || !reportZone.MatchString(zone) || !previousStart.Before(start) || !start.Before(end) || end.After(time.Now()) {
		return engineReport{}, unavailable
	}
	body, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/call",
		"params": map[string]any{
			"name": reportTool,
			"arguments": map[string]any{
				"carId": car, "frequency": frequency, "timeZone": zone,
				"asOf": end.UTC().Format(time.RFC3339), "includeHighlights": true,
			},
			"_meta": map[string]any{
				"io.modelcontextprotocol/protocolVersion":    reportProtocol,
				"io.modelcontextprotocol/clientInfo":         map[string]string{"name": "atrium-drive", "version": "1"},
				"io.modelcontextprotocol/clientCapabilities": struct{}{},
			},
		},
	})
	if err != nil {
		return engineReport{}, unavailable
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url, bytes.NewReader(body))
	if err != nil {
		return engineReport{}, unavailable
	}
	req.Header.Set("Accept", "application/json, text/event-stream")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("MCP-Protocol-Version", reportProtocol)
	req.Header.Set("Mcp-Method", "tools/call")
	req.Header.Set("Mcp-Name", reportTool)
	res, err := c.client.Do(req)
	if err != nil {
		return engineReport{}, unavailable
	}
	defer res.Body.Close()
	media, _, _ := strings.Cut(res.Header.Get("Content-Type"), ";")
	if res.StatusCode != http.StatusOK || len(res.Header.Values("Content-Type")) != 1 ||
		!strings.EqualFold(strings.TrimSpace(media), "application/json") || len(res.Header.Values("Mcp-Session-Id")) != 0 {
		return engineReport{}, unavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, maxReportResponse+1))
	var id int
	kind := "complete"
	var rpc string
	var failed bool
	var result, raw, ignored json.RawMessage
	if err != nil || len(data) > maxReportResponse ||
		!reportFields(data, map[string]any{"jsonrpc": &rpc, "id": &id, "result": &result}) || rpc != "2.0" || id != 1 ||
		!reportFields(result, map[string]any{"structuredContent": &raw, "isError": &failed, "content": &ignored, "_meta": &ignored, "resultType": &kind}, "isError", "content", "_meta", "resultType") || failed || kind != "complete" {
		return engineReport{}, unavailable
	}
	return decodeEngineReport(raw, frequency, zone, previousStart, start, end)
}

var reportMoney = regexp.MustCompile(`^"-?(?:0|[1-9][0-9]{0,21})\.[0-9]{2}"$`)
var reportPrice = regexp.MustCompile(`^"-?(?:0|[1-9][0-9]{0,13})\.[0-9]{4}"$`)

// MCP returns exact database decimals as strings. Only measurements can be null.
func readReportMetric(name string, raw json.RawMessage, m *reportMetric) bool {
	if string(raw) == "null" {
		return true
	}
	price := name == "gridPricePerKWh" || name == "knownCost"
	if price {
		if (name == "knownCost" && !reportMoney.Match(raw)) || (name == "gridPricePerKWh" && !reportPrice.Match(raw)) {
			return false
		}
		raw = raw[1 : len(raw)-1]
	}
	if json.Unmarshal(raw, &m.Float64) != nil || (!price && math.Round(m.Float64*10)/10 != m.Float64) {
		return false
	}
	m.Valid = true
	return true
}

// Consume exact field names once. Struct decoding would fold case, accept duplicates and turn null counts into zero.
func reportFields(raw json.RawMessage, fields map[string]any, optional ...string) bool {
	d := json.NewDecoder(bytes.NewReader(raw))
	if token, err := d.Token(); err != nil || token != json.Delim('{') {
		return false
	}
	for d.More() {
		key, err := d.Token()
		name, ok := key.(string)
		dst := fields[name]
		var value json.RawMessage
		if err != nil || !ok || dst == nil || d.Decode(&value) != nil {
			return false
		}
		delete(fields, name)
		if nested, ok := dst.(*json.RawMessage); ok {
			*nested = value
		} else if metric, ok := dst.(*reportMetric); ok {
			if !readReportMetric(name, value, metric) {
				return false
			}
		} else if measurement, ok := dst.(**float64); ok {
			if json.Unmarshal(value, measurement) != nil {
				return false
			}
		} else if string(value) == "null" || json.Unmarshal(value, dst) != nil {
			return false
		} else if count, ok := dst.(*int); ok && (*count < 0 || *count > math.MaxInt32) {
			return false
		}
	}
	for _, name := range optional {
		delete(fields, name)
	}
	token, err := d.Token()
	return err == nil && token == json.Delim('}') && len(fields) == 0 && d.Decode(new(any)) == io.EOF
}

func reportCoverage(total, known int) string {
	switch {
	case total == 0:
		return "none"
	case known == 0:
		return "missing"
	case known == total:
		return "complete"
	default:
		return "partial"
	}
}

func decodeReportPeriod(raw json.RawMessage, start, end time.Time, p *periodEvidence, above, invalid *int) bool {
	var since, until, covered, distance, driving, added, grid, cost, efficiency, price string
	var coverage json.RawMessage
	if !reportFields(raw, map[string]any{
		"start": &since, "end": &until, "partial": &p.Partial, "coverage": &coverage,
		"trips": &p.Trips, "measured": &p.Measured, "consumption": &p.Consumption,
		"measuredKm": &p.MeasuredKm, "energyTripKm": &p.EnergyTripKm, "estimatedDrivingKWh": &p.EstimatedDrivingKWh,
		"consumptionWhKm": &p.ConsumptionWhKm, "charges": &p.Charges, "addedCharges": &p.AddedCharges,
		"gridCharges": &p.GridCharges, "priced": &p.Priced, "paired": &p.Paired, "rateCharges": &p.RateCharges,
		"rangeCharges": &p.Range, "addedKWh": &p.AddedKWh, "gridKWh": &p.GridKWh,
		"efficiencyPercent": &p.EfficiencyPercent, "knownCost": &p.KnownCost, "gridPricePerKWh": &p.GridPricePerKWh,
	}) || since != start.UTC().Format(time.RFC3339) || until != end.UTC().Format(time.RFC3339) ||
		!reportFields(coverage, map[string]any{
			"time": &covered, "distance": &distance, "drivingEnergy": &driving,
			"added": &added, "grid": &grid, "cost": &cost, "chargeEfficiency": &efficiency,
			"gridPrice": &price, "invalidCosts": invalid, "aboveInput": above,
		}) {
		return false
	}
	wantCost := reportCoverage(p.Charges, p.Priced)
	if *invalid > 0 {
		wantCost = "invalid"
	}
	if p.Measured > p.Trips || p.Consumption > p.Measured || p.Range > p.Charges ||
		p.AddedCharges > p.Charges || p.GridCharges > p.Charges || p.Priced > p.Charges-*invalid ||
		p.Paired > min(p.AddedCharges, p.GridCharges)-*above || p.RateCharges > min(p.GridCharges, p.Priced) ||
		p.Paired-p.RateCharges > p.Charges-p.Priced || p.RateCharges-p.Paired-*above > p.Charges-p.AddedCharges ||
		(p.Partial && covered != "partial") || (!p.Partial && covered != "complete") ||
		distance != reportCoverage(p.Trips, p.Measured) || driving != reportCoverage(p.Trips, p.Consumption) ||
		added != reportCoverage(p.Charges, p.AddedCharges) || grid != reportCoverage(p.Charges, p.GridCharges) ||
		cost != wantCost || efficiency != reportCoverage(p.Charges, p.Paired) || price != reportCoverage(p.Charges, p.RateCharges) {
		return false
	}
	// Small positive readings can round to zero. Presence follows the matched sample count.
	matches := func(m reportMetric, n int) bool { return m.Valid == (n > 0) && m.Float64 >= 0 }
	return matches(p.MeasuredKm, p.Measured) && matches(p.EnergyTripKm, p.Consumption) &&
		p.EnergyTripKm.Float64 <= p.MeasuredKm.Float64 && (p.Consumption != p.Measured || p.MeasuredKm == p.EnergyTripKm) &&
		matches(p.EstimatedDrivingKWh, p.Consumption) && matches(p.ConsumptionWhKm, p.Consumption) &&
		matches(p.AddedKWh, p.AddedCharges) && matches(p.GridKWh, p.GridCharges) &&
		matches(p.EfficiencyPercent, p.Paired) && p.EfficiencyPercent.Float64 <= 100 &&
		p.KnownCost.Valid == (p.Priced > 0) && p.GridPricePerKWh.Valid == (p.RateCharges > 0)
}

func decodeEngineReport(raw json.RawMessage, frequency, zone string, previousStart, start, end time.Time) (engineReport, error) {
	var r engineReport
	var current, previous, highlights json.RawMessage
	var source, attribution, basis string
	var previousAbove, previousInvalid int
	e := &r.Evidence
	if !reportFields(raw, map[string]any{
		"version": &r.Version, "revision": &r.Revision, "frequency": &r.Frequency, "timeZone": &r.Zone,
		"range": &r.Range, "rangeSource": &source, "attribution": &attribution, "basis": &basis,
		"current": &current, "previous": &previous, "comparableDriving": &e.ComparableDriving, "highlights": &highlights,
		"consumptionChangePercent": &e.ConsumptionChangePercent, "energyChangeKWh": &e.EnergyChangeKWh,
		"distanceContributionKWh": &e.DistanceContributionKWh, "rateContributionKWh": &e.RateContributionKWh,
	}, "highlights") || r.Version != "consumption-v1" || !hexSecret.MatchString(r.Revision) || r.Frequency != frequency || r.Zone != zone ||
		attribution != "end_date" || basis == "" || (r.Range != "rated" && r.Range != "ideal") ||
		source != "settings.preferred_range" ||
		!decodeReportPeriod(current, start, end, &e.Current, &r.AboveInput, &r.InvalidCosts) ||
		!decodeReportPeriod(previous, previousStart, start, &e.Previous, &previousAbove, &previousInvalid) {
		return engineReport{}, unavailable
	}
	complete := func(p periodEvidence) bool { return !p.Partial && p.Trips > 0 && p.Consumption == p.Trips }
	comparable := complete(e.Current) && complete(e.Previous)
	if (e.Current.Partial && (!e.Previous.Partial || e.Previous.Trips > 0 || e.Previous.Charges > 0)) ||
		e.ComparableDriving != comparable || e.ConsumptionChangePercent.Valid != comparable || e.EnergyChangeKWh.Valid != comparable ||
		e.DistanceContributionKWh.Valid != comparable || e.RateContributionKWh.Valid != comparable || e.ConsumptionChangePercent.Float64 < -100 {
		return engineReport{}, unavailable
	}
	// Each term was rounded independently from the unrounded engine totals.
	if comparable && (math.Abs(e.EnergyChangeKWh.Float64-e.DistanceContributionKWh.Float64-e.RateContributionKWh.Float64) > 0.15 ||
		math.Abs(e.Current.EstimatedDrivingKWh.Float64-e.Previous.EstimatedDrivingKWh.Float64-e.EnergyChangeKWh.Float64) > 0.15) {
		return engineReport{}, unavailable
	}
	if len(highlights) != 0 && string(highlights) != "null" {
		var err error
		r.Highlights, err = decodeHighlights(highlights, frequency)
		if err != nil {
			return engineReport{}, unavailable
		}
	}
	r.PreviousStart, r.Start, r.End = previousStart.Unix(), start.Unix(), end.Unix()
	return r, nil
}
