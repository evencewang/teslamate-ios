package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestFocusRequiresActualContributors(t *testing.T) {
	const data = `{"week":{"drives":3,"observedDrives":3,"motionDrives":1,"powerDrives":2,"motionCoverage":90,"powerCoverage":81,"hardAccelerations":14.2,"hardBraking":23,"recoveredKWh":4.5,"regenPercent":24}}`
	h, err := decodeHighlights([]byte(data), "week")
	if err != nil {
		t.Fatal(err)
	}
	r := engineReport{Highlights: h}
	focus := r.modelFocus()
	if strings.Contains(focus, "14.2") || !strings.Contains(focus, "4.5") {
		t.Fatal("motion and power need independent contributors")
	}
	reply, _ := json.Marshal(h)
	if strings.Contains(string(reply), "motionDrives") || !strings.Contains(string(reply), "14.2") {
		t.Fatal("wrong phone projection")
	}
	h.Week.motionDrives, h.Week.powerDrives = 2, 1
	if focus := r.modelFocus(); !strings.Contains(focus, "14.2") || strings.Contains(focus, "4.5") {
		t.Fatal("power from one trip")
	}
	*h.Week.MotionCoverage = 79.9
	if strings.Contains(r.modelFocus(), "14.2") {
		t.Fatal("low time coverage")
	}
	var before, after reportEvidence
	before.focus = "unavailable"
	after.focus = focus
	if before.changed(after) || after.changed(before) {
		t.Fatal("outage gained an extra call")
	}
	before.Current.Priced++
	if !before.changed(after) {
		t.Fatal("missed a real edit during outage")
	}
	before = after
	before.focus = r.modelFocus()
	if !before.changed(after) {
		t.Fatal("missed new telemetry")
	}
}

func TestAnnualFocusWithholdsThePeak(t *testing.T) {
	h, err := decodeHighlights([]byte(`{"year":{"samples":21,"recentSamples":10,"confidence":"supported","usableKWh":64.7,"belowPeakPercent":3.5}}`), "year")
	if err != nil {
		t.Fatal(err)
	}
	focus := (engineReport{Highlights: h}).modelFocus()
	if strings.Contains(focus, "64.7") || !strings.Contains(focus, "3.5") || *h.Year.UsableKWh != 64.7 {
		t.Fatal("must not allow deriving a single peak from the model input")
	}
}

func TestHighlightsRequireAnExactSection(t *testing.T) {
	const sample = `{"month":{"sessions":2,"fast":2,"other":0,"unknown":0,"heating":1,"heatingKnown":1}}`
	h, err := decodeHighlights([]byte(sample), "month")
	if err != nil || strings.Contains((engineReport{Highlights: h}).modelFocus(), "heating") {
		t.Fatal("single charging observation")
	}
	for _, bad := range []string{
		strings.Replace(sample, `"other":0,`, "", 1), strings.Replace(sample, `"other":0`, `"other":null`, 1),
		strings.Replace(sample, `"other":0`, `"Other":0`, 1), strings.Replace(sample, `"other":0`, `"other":0,"other":0`, 1),
		strings.Replace(sample, `"fast":2`, `"fast":1`, 1), strings.Replace(sample, `"other":0`, `"other":0,"id":1`, 1),
		strings.Replace(sample, "month", "year", 1),
	} {
		if _, err := decodeHighlights([]byte(bad), "month"); err == nil {
			t.Fatal("accepted malformed highlight")
		}
	}
}
