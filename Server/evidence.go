package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"math"
)

// Keep cache equality by value while distinguishing an unknown measurement from zero.
type reportMetric struct{ sql.NullFloat64 }

func (m reportMetric) MarshalJSON() ([]byte, error) {
	if !m.Valid {
		return []byte("null"), nil
	}
	return json.Marshal(m.Float64)
}

type periodEvidence struct {
	reportCounts
	Partial             bool         `json:"partial"`
	AddedCharges        int          `json:"addedCharges"`
	GridCharges         int          `json:"gridCharges"`
	RateCharges         int          `json:"rateCharges"`
	MeasuredKm          reportMetric `json:"measuredKm"`
	EnergyTripKm        reportMetric `json:"energyTripKm"`
	EstimatedDrivingKWh reportMetric `json:"estimatedDrivingKWh"`
	ConsumptionWhKm     reportMetric `json:"consumptionWhKm"`
	AddedKWh            reportMetric `json:"addedKWh"`
	GridKWh             reportMetric `json:"gridKWh"`
	EfficiencyPercent   reportMetric `json:"efficiencyPercent"`
	KnownCost           reportMetric `json:"knownCost"`
	GridPricePerKWh     reportMetric `json:"gridPricePerKWh"`
}

type reportEvidence struct {
	frequency, focus         string         // Explicitly projected separately for structured analysis.
	Current                  periodEvidence `json:"current"`
	Previous                 periodEvidence `json:"previous"`
	ComparableDriving        bool           `json:"comparableDriving"`
	ConsumptionChangePercent reportMetric   `json:"consumptionChangePercent"`
	EnergyChangeKWh          reportMetric   `json:"energyChangeKWh"`
	DistanceContributionKWh  reportMetric   `json:"distanceContributionKWh"`
	RateContributionKWh      reportMetric   `json:"rateContributionKWh"`
}

// Check the report start and archive revision in the same snapshot as the totals.
// Keep the first recorded start across all history, even for periods with no sessions.
const evidenceQuery = `
WITH bounds AS (
    SELECT date_trunc($1::text, now()) AS until,
           CASE $1::text WHEN 'week' THEN interval '1 week'
               WHEN 'month' THEN interval '1 month' WHEN 'year' THEN interval '1 year' END AS step
    FROM atrium_mobile.archive_scope
    WHERE scope = $2 AND (SELECT payload->>'version' FROM atrium_mobile.archive_pages WHERE page_offset = 0) = $4
), periods AS (
    SELECT n, (until - n * step) AT TIME ZONE 'UTC' AS since,
           (until - (n - 1) * step) AT TIME ZONE 'UTC' AS until
    FROM bounds CROSS JOIN generate_series(1, 2) n
    WHERE extract(epoch FROM until - step)::bigint = $3
), activity AS MATERIALIZED (
    SELECT kind, start_date, end_date,
           CASE WHEN distance >= 0 AND distance < 'Infinity' THEN distance END AS km,
           CASE WHEN distance > 0 AND distance < 'Infinity' AND energy > 0 AND energy < 'Infinity' THEN energy END AS driving,
           CASE WHEN charge_energy_added >= 0 AND charge_energy_added < 'Infinity' THEN charge_energy_added END AS added,
           CASE WHEN charge_energy_used >= 0 AND charge_energy_used < 'Infinity' THEN charge_energy_used END AS grid,
           CASE WHEN cost > '-Infinity' AND cost < 'Infinity' THEN cost END AS price,
           end_battery_level BETWEEN 50 AND 100 AND finish > 0 AND finish < 'Infinity' AS has_range
    FROM atrium_mobile.archive
), samples AS (
    SELECT p.n, p.since, a.*, grid > 0 AND added BETWEEN 0 AND grid AS paired,
           grid > 0 AND price IS NOT NULL AS rated
    FROM periods p LEFT JOIN activity a ON a.end_date >= p.since AND a.end_date < p.until
)
SELECT coalesce((SELECT min(start_date) FROM activity) > since, true),
       count(*) FILTER (WHERE kind = 'trip'), count(km), count(driving),
       count(*) FILTER (WHERE kind = 'charge'), count(price),
       count(*) FILTER (WHERE paired), count(*) FILTER (WHERE has_range),
       count(added), count(grid), count(*) FILTER (WHERE rated),
       sum(km), sum(km) FILTER (WHERE driving IS NOT NULL), sum(driving),
       1000 * sum(driving) / nullif(sum(km) FILTER (WHERE driving IS NOT NULL), 0),
       round(sum(added), 1), round(sum(grid), 1),
       round(100 * sum(added) FILTER (WHERE paired) / nullif(sum(grid) FILTER (WHERE paired), 0), 1),
       round(sum(price), 2),
       round(sum(price) FILTER (WHERE rated) / nullif(sum(grid) FILTER (WHERE rated), 0), 4)
FROM samples GROUP BY n, since ORDER BY n`

func readEvidence(ctx context.Context, db *sql.DB, period, scope string, start int64, revision string) (reportEvidence, error) {
	if (period != "week" && period != "month" && period != "year") || start <= 0 ||
		!hexSecret.MatchString(scope) || !hexSecret.MatchString(revision) {
		return reportEvidence{}, unavailable
	}
	rows, err := db.QueryContext(ctx, evidenceQuery, period, scope, start, revision)
	if err != nil {
		return reportEvidence{}, err
	}
	defer rows.Close()
	var r reportEvidence
	for i, p := range []*periodEvidence{&r.Current, &r.Previous} {
		if !rows.Next() {
			if err := rows.Err(); err != nil {
				return reportEvidence{}, err
			}
			if i == 0 {
				return reportEvidence{}, sql.ErrNoRows
			}
			return reportEvidence{}, unavailable
		}
		err := rows.Scan(&p.Partial, &p.Trips, &p.Measured, &p.Consumption, &p.Charges, &p.Priced, &p.Paired, &p.Range,
			&p.AddedCharges, &p.GridCharges, &p.RateCharges, &p.MeasuredKm, &p.EnergyTripKm, &p.EstimatedDrivingKWh,
			&p.ConsumptionWhKm, &p.AddedKWh, &p.GridKWh, &p.EfficiencyPercent, &p.KnownCost, &p.GridPricePerKWh)
		if err != nil {
			return reportEvidence{}, err
		}
	}
	if rows.Next() {
		return reportEvidence{}, unavailable
	}
	if err := rows.Err(); err != nil {
		return reportEvidence{}, err
	}
	return r.summarized(), nil
}

func (p periodEvidence) fullDriving() bool {
	return !p.Partial && p.Trips > 0 && p.Consumption == p.Trips && p.MeasuredKm.Valid &&
		p.EstimatedDrivingKWh.Valid && p.ConsumptionWhKm.Valid && p.ConsumptionWhKm.Float64 > 0
}

func tenth(value float64) reportMetric {
	if math.Abs(value) < 0.05 {
		value = 0
	}
	return reportMetric{sql.NullFloat64{Float64: math.Round(value*10) / 10, Valid: true}}
}

func (r reportEvidence) summarized() reportEvidence {
	c, p := &r.Current, &r.Previous
	r.ComparableDriving = c.fullDriving() && p.fullDriving()
	if r.ComparableDriving {
		// Match ConsumptionReport.energyChange before rounding the evidence.
		newRate, oldRate := c.ConsumptionWhKm.Float64, p.ConsumptionWhKm.Float64
		r.ConsumptionChangePercent = tenth(100 * (newRate - oldRate) / oldRate)
		r.EnergyChangeKWh = tenth(c.EstimatedDrivingKWh.Float64 - p.EstimatedDrivingKWh.Float64)
		r.DistanceContributionKWh = tenth((c.MeasuredKm.Float64 - p.MeasuredKm.Float64) * oldRate / 1000)
		r.RateContributionKWh = tenth(c.MeasuredKm.Float64 * (newRate - oldRate) / 1000)
	}
	for _, period := range []*periodEvidence{c, p} {
		for _, m := range []*reportMetric{&period.MeasuredKm, &period.EnergyTripKm, &period.EstimatedDrivingKWh, &period.ConsumptionWhKm} {
			if m.Valid {
				*m = tenth(m.Float64)
			}
		}
	}
	return r
}
