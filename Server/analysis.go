package main

import (
	"context"
	"encoding/json"
	"io"
	"regexp"
	"slices"
	"strings"
)

type analysisService struct {
	reanalyze bool
	read      func(context.Context, string, string, int64, string) (reportEvidence, error)
	write     func(context.Context, reportEvidence) (adviceResult, error)
}

const analysisSchema = `{"type":"object","properties":{"summary":{"type":"string"},"detail":{"type":"string"},"tasks":{"type":"array","items":{"type":"string","enum":["prices","distance","coverage","usage","charging","range"]}}},"required":["summary","detail","tasks"],"additionalProperties":false}`

// Suppress single readings and totals that expose one reading by subtraction.
func (r reportEvidence) forModel() reportEvidence {
	for _, p := range []*periodEvidence{&r.Current, &r.Previous} {
		if p.Measured < 2 || (p.Consumption >= 2 && p.Measured-p.Consumption == 1) {
			p.MeasuredKm = reportMetric{}
		}
		if p.Consumption < 2 {
			p.EstimatedDrivingKWh, p.EnergyTripKm, p.ConsumptionWhKm = reportMetric{}, reportMetric{}, reportMetric{}
			r.ComparableDriving = false
			r.ConsumptionChangePercent, r.EnergyChangeKWh = reportMetric{}, reportMetric{}
			r.DistanceContributionKWh, r.RateContributionKWh = reportMetric{}, reportMetric{}
		}
		if p.GridCharges < 2 {
			p.GridKWh = reportMetric{}
		}
		if p.AddedCharges < 2 {
			p.AddedKWh = reportMetric{}
		}
		if p.Paired < 2 || p.AddedCharges-p.Paired == 1 || p.GridCharges-p.Paired == 1 {
			p.EfficiencyPercent = reportMetric{}
		}
		// Successive partial totals could reveal each newly entered price.
		if p.Priced < 2 || p.Priced != p.Charges {
			p.KnownCost = reportMetric{}
		}
		if !p.KnownCost.Valid || p.RateCharges < 2 || p.Priced-p.RateCharges == 1 || p.GridCharges-p.RateCharges == 1 {
			p.GridPricePerKWh = reportMetric{}
		}
	}
	return r
}

func (b *bedrock) analyze(ctx context.Context, evidence reportEvidence) (adviceResult, error) {
	choices := evidence.Current.choices()
	input, err := json.Marshal(struct {
		Evidence reportEvidence
		Eligible []string
	}{evidence.forModel(), append([]string{}, choices...)})
	if err != nil {
		return adviceResult{}, unavailable
	}
	prompt := "Explain this EV owner's completed period in concise everyday English using only Evidence. " +
		"Write summary as one specific takeaway under 180 characters, and detail as one or two distinct sentences under 370 characters. " +
		"When comparableDriving is true, explain the change in estimated driving energy using the distance and consumption-rate contributions. Distinguish driving more from using more energy per distance. " +
		"Otherwise do not compare driving periods. Identify the most useful current reading, and state any coverage gap and why it matters. " +
		"Partial means incomplete time coverage. A null value is unknown or withheld for privacy. Never treat unpriced charging as free. Do not compare incomplete costs. Charging energy is separate from driving energy. " +
		"Give a concrete check using the report, never a cause you cannot observe, a diagnosis, a prediction or vehicle instructions. " +
		"The app displays all figures separately. Use only plain words, spaces, commas and periods. End each sentence with a period. No digits, links, markdown, dates, field names, quotes or lists. " +
		"For tasks choose one or two distinct IDs from Eligible, or an empty array if none. " + checkDescriptions + string(input)
	d, err := b.converse(ctx, prompt, "consumption_analysis", analysisSchema, 384)
	if err != nil {
		return adviceResult{}, err
	}
	return parseAdvice(d, choices, true)
}

// Read-only prose. The app supplies every number, destination and interaction.
var prose = regexp.MustCompile(`^[A-Za-z][A-Za-z ,.'’()–—-]+[.!?]$`)
var unsafeProse = regexp.MustCompile(`(?i)(?:[a-z]\.[a-z]|https?|www|ABSK|unlock|passcode|password|vehicle command|api key|sign in|\b(?:disable|enable|alarm|lock|drive faster|brake|steer|start charging|stop charging|wake|password|autopilot|send|click|navigate|install|safety|accelerate|ignore|reset)\b)`)

func validProse(s string, limit int) bool {
	return len(s) >= 12 && len(s) <= limit && prose.MatchString(s) && !unsafeProse.MatchString(s)
}

// Models sometimes omit a headline's final stop or join clauses with a colon.
func readProse(d *json.Decoder, dst *string, limit int) bool {
	if *dst != "" || d.Decode(dst) != nil {
		return false
	}
	s := strings.TrimSpace(*dst)
	s = strings.ReplaceAll(strings.ReplaceAll(s, ": ", " — "), "; ", " — ")
	if len(s) > 0 && !strings.ContainsAny(s[len(s)-1:], ".!?") {
		s += "."
	}
	*dst = s
	return validProse(s, limit)
}

// Check the exact fields, including duplicate keys, even with a provider-side schema.
func parseAdvice(d *json.Decoder, choices []string, written bool) (adviceResult, error) {
	var result adviceResult
	bad := adviceResult{}
	first, err := d.Token()
	if err != nil || first != json.Delim('{') {
		return bad, unavailable
	}
	for d.More() {
		key, err := d.Token()
		if err != nil {
			return bad, unavailable
		}
		switch key {
		case "summary":
			if !written || !readProse(d, &result.Summary, 256) {
				return bad, unavailable
			}
		case "detail":
			if !written || !readProse(d, &result.Detail, 512) {
				return bad, unavailable
			}
		case "tasks":
			if result.Tasks != nil || d.Decode(&result.Tasks) != nil || result.Tasks == nil || len(result.Tasks) > 2 {
				return bad, unavailable
			}
		default:
			return bad, unavailable
		}
	}
	end, err := d.Token()
	if err != nil || end != json.Delim('}') || d.Decode(new(any)) != io.EOF || result.Tasks == nil ||
		(len(choices) > 0 && len(result.Tasks) == 0) || (written && (result.Summary == "" || result.Detail == "" || strings.EqualFold(result.Summary, result.Detail))) {
		return bad, unavailable
	}
	for i, id := range result.Tasks {
		if !slices.Contains(choices, id) || slices.Contains(result.Tasks[:i], id) {
			return bad, unavailable
		}
	}
	return result, nil
}
