package main

import (
	"database/sql"
	"encoding/json"
	"reflect"
	"testing"
)

func TestEvidenceJSON(t *testing.T) {
	p := periodEvidence{
		reportCounts: reportCounts{Trips: 2, Measured: 1, Charges: 3, Priced: 1, Paired: 1, Range: 2},
		Partial:      true, AddedCharges: 2, GridCharges: 1, RateCharges: 1,
		MeasuredKm: tenth(50), AddedKWh: tenth(30), GridKWh: tenth(20), EfficiencyPercent: tenth(85),
	}
	if p.KnownCost.Scan([]byte("0.00")) != nil || p.GridPricePerKWh.Scan([]byte("0.0000")) != nil {
		t.Fatal("zero cost must be measured")
	}
	r := reportEvidence{Current: p, Previous: p}.summarized()
	data, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	period := map[string]any{
		"trips": 2.0, "measuredTrips": 1.0, "energyTrips": 0.0, "charges": 3.0, "pricedCharges": 1.0,
		"pairedCharges": 1.0, "rangeCharges": 2.0, "partial": true, "addedCharges": 2.0, "gridCharges": 1.0,
		"rateCharges": 1.0, "measuredKm": 50.0, "energyTripKm": nil, "estimatedDrivingKWh": nil,
		"consumptionWhKm": nil, "addedKWh": 30.0, "gridKWh": 20.0, "efficiencyPercent": 85.0,
		"knownCost": 0.0, "gridPricePerKWh": 0.0,
	}
	want := map[string]any{
		"current": period, "previous": period, "comparableDriving": false,
		"consumptionChangePercent": nil, "energyChangeKWh": nil, "distanceContributionKWh": nil, "rateContributionKWh": nil,
	}
	var got map[string]any
	if json.Unmarshal(data, &got) != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("unexpected report fields: %s", data)
	}
}

func TestEvidenceComparison(t *testing.T) {
	total := func(km, kWh float64) periodEvidence {
		return periodEvidence{
			reportCounts: reportCounts{Trips: 2, Measured: 2, Consumption: 2},
			MeasuredKm:   tenth(km), EnergyTripKm: tenth(km),
			EstimatedDrivingKWh: reportMetric{sql.NullFloat64{Float64: kWh, Valid: true}},
			ConsumptionWhKm:     reportMetric{sql.NullFloat64{Float64: kWh * 1000 / km, Valid: true}},
		}
	}
	current, previous := total(2000, 299.92), total(1000, 200.04)
	got := reportEvidence{Current: current, Previous: previous}.summarized()
	if !got.ComparableDriving || got.ConsumptionChangePercent != tenth(-25) || got.EnergyChangeKWh != tenth(99.9) ||
		got.DistanceContributionKWh != tenth(200) || got.RateContributionKWh != tenth(-100.2) ||
		got.Current.EstimatedDrivingKWh != tenth(299.9) || got.Current.ConsumptionWhKm != tenth(150) {
		t.Fatalf("changes must use unrounded rates: %+v", got)
	}
	partial, missing, unmeasured := current, current, current
	partial.Partial = true
	missing.Consumption--
	unmeasured.EstimatedDrivingKWh = reportMetric{}
	for _, incomplete := range []periodEvidence{{}, partial, missing, unmeasured} {
		for _, r := range []reportEvidence{{Current: incomplete, Previous: previous}, {Current: current, Previous: incomplete}} {
			v := r.summarized()
			if v.ComparableDriving || v.ConsumptionChangePercent.Valid || v.EnergyChangeKWh.Valid ||
				v.DistanceContributionKWh.Valid || v.RateContributionKWh.Valid {
				t.Fatal("incomplete driving comparison")
			}
		}
	}
}
