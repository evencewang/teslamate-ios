package main

import (
	"bytes"
	"encoding/json"
	"math"
)

// Only these aggregate fields can reach Drive. No source row, ID, timestamp
// or free-form text is forwarded from an optional telemetry tool.
type reportHighlights struct {
	Week  *drivingHighlights  `json:"week,omitempty"`
	Month *chargingHighlights `json:"month,omitempty"`
	Year  *batteryHighlights  `json:"year,omitempty"`
}

type drivingHighlights struct {
	motionDrives, powerDrives int
	Drives                    int      `json:"drives"`
	ObservedDrives            int      `json:"observedDrives"`
	MotionCoverage            *float64 `json:"motionCoverage"`
	PowerCoverage             *float64 `json:"powerCoverage"`
	HardAccelerations         *float64 `json:"hardAccelerations"`
	HardBraking               *float64 `json:"hardBraking"`
	RecoveredKWh              *float64 `json:"recoveredKWh"`
	RegenPercent              *float64 `json:"regenPercent"`
}

type chargingHighlights struct {
	Sessions     int `json:"sessions"`
	Fast         int `json:"fast"`
	Other        int `json:"other"`
	Unknown      int `json:"unknown"`
	Heating      int `json:"heating"`
	HeatingKnown int `json:"heatingKnown"`
}

type batteryHighlights struct {
	Samples          int      `json:"samples"`
	RecentSamples    int      `json:"recentSamples"`
	Confidence       string   `json:"confidence"`
	UsableKWh        *float64 `json:"usableKWh"`
	BelowPeakPercent *float64 `json:"belowPeakPercent"`
}

// The model never sees the enclosing tool envelope or individual measurements.
func (r engineReport) modelFocus() string {
	h := r.Highlights
	if h == nil {
		return "unavailable"
	}
	var allowed any
	switch {
	case h.Week != nil:
		v := *h.Week
		if v.ObservedDrives < 2 {
			return "unavailable"
		}
		if v.motionDrives < 2 || v.MotionCoverage == nil || *v.MotionCoverage < 80 {
			v.HardAccelerations, v.HardBraking = nil, nil
		}
		if v.powerDrives < 2 || v.PowerCoverage == nil || *v.PowerCoverage < 80 {
			v.RecoveredKWh, v.RegenPercent = nil, nil
		}
		allowed = v
	case h.Month != nil:
		v := h.Month
		if v.Sessions < 2 {
			return "unavailable"
		}
		counts := map[string]int{"sessions": v.Sessions, "fast": v.Fast, "other": v.Other, "unknown": v.Unknown}
		if v.HeatingKnown >= 2 {
			counts["heating"] = v.Heating
			counts["heatingKnown"] = v.HeatingKnown
		}
		allowed = counts
	case h.Year != nil && h.Year.Confidence == "supported":
		// The percentage and absolute capacity together would reveal the single peak reading.
		v := *h.Year
		v.UsableKWh = nil
		allowed = v
	default:
		return "unavailable"
	}
	data, err := json.Marshal(allowed)
	if err != nil {
		return "unavailable"
	}
	return string(data)
}

func boundedMetric(n *float64, max float64) bool {
	return n == nil || (*n >= 0 && *n <= max && !math.IsNaN(*n))
}

func decodeHighlights(raw json.RawMessage, frequency string) (*reportHighlights, error) {
	if len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return nil, nil
	}
	var fields json.RawMessage
	if !reportFields(raw, map[string]any{frequency: &fields}) {
		return nil, unavailable
	}
	var h reportHighlights
	switch frequency {
	case "week":
		v := new(drivingHighlights)
		h.Week = v
		if !reportFields(fields, map[string]any{
			"drives": &v.Drives, "observedDrives": &v.ObservedDrives, "motionDrives": &v.motionDrives, "powerDrives": &v.powerDrives,
			"motionCoverage": &v.MotionCoverage, "powerCoverage": &v.PowerCoverage, "hardAccelerations": &v.HardAccelerations,
			"hardBraking": &v.HardBraking, "recoveredKWh": &v.RecoveredKWh, "regenPercent": &v.RegenPercent,
		}) || v.Drives < 1 || v.Drives > 4000 || v.ObservedDrives > v.Drives ||
			v.motionDrives > v.ObservedDrives || v.powerDrives > v.ObservedDrives ||
			!boundedMetric(v.MotionCoverage, 100) || !boundedMetric(v.PowerCoverage, 100) ||
			!boundedMetric(v.HardAccelerations, 1e7) || !boundedMetric(v.HardBraking, 1e7) ||
			!boundedMetric(v.RecoveredKWh, 1e6) || !boundedMetric(v.RegenPercent, 1e6) {
			return nil, unavailable
		}
	case "month":
		v := new(chargingHighlights)
		h.Month = v
		if !reportFields(fields, map[string]any{
			"sessions": &v.Sessions, "fast": &v.Fast, "other": &v.Other, "unknown": &v.Unknown,
			"heating": &v.Heating, "heatingKnown": &v.HeatingKnown,
		}) || v.Sessions < 1 || v.Sessions > 100000 || v.Unknown != v.Sessions-v.Fast-v.Other ||
			v.Heating > v.HeatingKnown || v.HeatingKnown > v.Fast {
			return nil, unavailable
		}
	case "year":
		v := new(batteryHighlights)
		h.Year = v
		if !reportFields(fields, map[string]any{
			"samples": &v.Samples, "recentSamples": &v.RecentSamples, "confidence": &v.Confidence,
			"usableKWh": &v.UsableKWh, "belowPeakPercent": &v.BelowPeakPercent,
		}) || v.Samples > 1000000 || v.RecentSamples > 10 || v.RecentSamples > v.Samples ||
			!boundedMetric(v.UsableKWh, 1000) || !boundedMetric(v.BelowPeakPercent, 100) ||
			(v.Confidence != "supported" && v.Confidence != "limited" && v.Confidence != "none") ||
			(v.Confidence != "supported" && v.BelowPeakPercent != nil) ||
			(v.Confidence == "supported" && (v.RecentSamples != 10 || v.UsableKWh == nil || v.BelowPeakPercent == nil)) {
			return nil, unavailable
		}
	default:
		return nil, unavailable
	}
	return &h, nil
}
