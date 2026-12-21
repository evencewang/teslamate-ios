package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"math"
	"net/http"
	"os"
	"strconv"
	"strings"
)

const maxProgress = 2048

type progressReader struct {
	scope string
	read  readSnapshot
}

func carScope(car int64) string {
	// Match archive_scope's sha256(int8send(id::bigint)) independently of the client.
	var id [8]byte
	binary.BigEndian.PutUint64(id[:], uint64(car))
	sum := sha256.Sum256(id[:])
	return hex.EncodeToString(sum[:])
}

func configuredProgress(db *sql.DB) *progressReader {
	raw := os.Getenv("DRIVE_PROGRESS_CAR_ID")
	car, err := strconv.ParseInt(raw, 10, 32)
	if err != nil || car <= 0 || strconv.FormatInt(car, 10) != raw {
		return nil
	}
	scope := carScope(car)
	return &progressReader{scope: scope, read: func(ctx context.Context) ([]byte, error) {
		var data []byte
		err := db.QueryRowContext(ctx, `SELECT current_drive FROM atrium_mobile.snapshot
			CROSS JOIN atrium_mobile.archive_scope WHERE scope = $1`, scope).Scan(&data)
		return data, err
	}}
}

// A missing measurement is omitted. Reject explicit nulls in this projection.
type progressValue float64

func (v progressValue) precise(scale float64) bool {
	return math.Round(float64(v)*scale)/scale == float64(v)
}

func (v progressValue) coverage() bool {
	return v >= 90 && v <= 100 && v.precise(100)
}

type driveRegen struct {
	Energy    progressValue  `json:"energyKWh"`
	Discharge progressValue  `json:"dischargeKWh"`
	Share     *progressValue `json:"sharePercent,omitempty"`
	Coverage  progressValue  `json:"coveragePercent"`
}

func (v *driveRegen) UnmarshalJSON(raw []byte) error {
	if !reportFields(raw, map[string]any{
		"energyKWh": &v.Energy, "dischargeKWh": &v.Discharge,
		"sharePercent": &v.Share, "coveragePercent": &v.Coverage,
	}, "sharePercent") || !v.Coverage.coverage() ||
		v.Energy < 0 || v.Energy > 1e5 || !v.Energy.precise(1e6) ||
		v.Discharge < 0 || v.Discharge > 1e5 || !v.Discharge.precise(1e6) ||
		(v.Share != nil && (v.Discharge < 0.10 || *v.Share < 0 || *v.Share > 1e8)) {
		return unavailable
	}
	return nil
}

type driveAcceleration struct {
	Hard int            `json:"hardEvents"`
	Mean *progressValue `json:"meanMps2,omitempty"`
	Peak *progressValue `json:"peakMps2,omitempty"`
	P95  *progressValue `json:"p95Mps2,omitempty"`
}

func (v *driveAcceleration) UnmarshalJSON(raw []byte) error {
	if !reportFields(raw, map[string]any{
		"hardEvents": &v.Hard, "meanMps2": &v.Mean, "peakMps2": &v.Peak, "p95Mps2": &v.P95,
	}, "meanMps2", "peakMps2", "p95Mps2") || v.Hard > 100000 ||
		(v.Mean == nil) != (v.Peak == nil) ||
		(v.Mean != nil && (*v.Mean < 0 || *v.Peak < *v.Mean || *v.Peak > 278)) ||
		(v.P95 != nil && (v.Peak == nil || *v.P95 < 0 || *v.P95 > *v.Peak)) {
		return unavailable
	}
	return nil
}

type currentDrive struct {
	Status               string             `json:"status"`
	Age                  *int32             `json:"ageSeconds,omitempty"`
	Elapsed              *int32             `json:"elapsedSeconds,omitempty"`
	Distance             *progressValue     `json:"distanceKm,omitempty"`
	Speed                *progressValue     `json:"speedKmH,omitempty"`
	Drop                 *int               `json:"batteryDrop,omitempty"`
	Energy               *progressValue     `json:"energyKWh,omitempty"`
	Consumption          *progressValue     `json:"consumptionWhKm,omitempty"`
	EnergyDistance       *progressValue     `json:"energyDistanceKm,omitempty"`
	Source               *string            `json:"energySource,omitempty"`
	Regen                *driveRegen        `json:"regen,omitempty"`
	Acceleration         *driveAcceleration `json:"acceleration,omitempty"`
	Braking              *driveAcceleration `json:"braking,omitempty"`
	AccelerationCoverage *progressValue     `json:"accelerationCoverage,omitempty"`
}

func (p *currentDrive) decode(raw []byte) bool {
	if len(raw) > maxProgress || !reportFields(raw, map[string]any{
		"status": &p.Status, "ageSeconds": &p.Age, "elapsedSeconds": &p.Elapsed,
		"distanceKm": &p.Distance, "speedKmH": &p.Speed, "batteryDrop": &p.Drop,
		"energyKWh": &p.Energy, "consumptionWhKm": &p.Consumption,
		"energyDistanceKm": &p.EnergyDistance, "energySource": &p.Source,
		"regen": &p.Regen, "acceleration": &p.Acceleration, "braking": &p.Braking, "accelerationCoverage": &p.AccelerationCoverage,
	}, "ageSeconds", "elapsedSeconds", "distanceKm", "speedKmH", "batteryDrop",
		"energyKWh", "consumptionWhKm", "energyDistanceKm", "energySource",
		"regen", "acceleration", "braking", "accelerationCoverage") {
		return false
	}
	switch p.Status {
	case "ambiguous", "unknown":
		return *p == (currentDrive{Status: p.Status})
	case "stale":
		return p.Age != nil && *p.Age >= 60 && *p == (currentDrive{Status: p.Status, Age: p.Age})
	case "active":
		if p.Age == nil || *p.Age < 0 || *p.Age >= 60 || (p.Elapsed != nil && *p.Elapsed < 0) ||
			(p.Speed != nil && (*p.Speed < 0 || *p.Speed > 500)) ||
			(p.Distance != nil && (p.Elapsed == nil || *p.Distance < 0 || *p.Distance > 1e8)) ||
			(p.Drop != nil && (*p.Drop < -100 || *p.Drop > 100)) {
			return false
		}
		if (p.Acceleration == nil) != (p.Braking == nil) || (p.Acceleration == nil) != (p.AccelerationCoverage == nil) ||
			(p.AccelerationCoverage != nil && !p.AccelerationCoverage.coverage()) {
			return false
		}
		if (p.Regen != nil || p.Acceleration != nil) && (p.Elapsed == nil || *p.Elapsed < 60 || p.Distance == nil || *p.Distance < 0.5) {
			return false
		}
		return p.validEnergy()
	default:
		return false
	}
}

func (p *currentDrive) validEnergy() bool {
	if p.Source == nil {
		return p.Regen == nil && p.Energy == nil && p.Consumption == nil && p.EnergyDistance == nil
	}
	if p.Distance == nil || p.Energy == nil || math.Abs(float64(*p.Energy)) > 1e5 ||
		(p.Consumption != nil && math.Abs(float64(*p.Consumption)) > 1e8) {
		return false
	}
	km := *p.Distance
	switch *p.Source {
	case "rated":
		// Distances are independently rounded to metres after SQL checks the unrounded 90% threshold.
		return *p.Energy >= 0 && p.Consumption != nil && *p.Consumption >= 0 &&
			p.EnergyDistance != nil && *p.EnergyDistance >= 1 && *p.EnergyDistance <= km && *p.EnergyDistance+0.001 >= 0.9*km
	case "power":
		// Net rounds to Wh, while each component rounds to a millionth of a kWh.
		if p.Regen == nil || !p.Energy.precise(1000) ||
			math.Abs(float64(*p.Energy-(p.Regen.Discharge-p.Regen.Energy))) > 0.0005011 {
			return false
		}
		if p.Regen.Coverage != 100 {
			return p.Consumption == nil && p.EnergyDistance == nil
		}
		return p.EnergyDistance != nil && *p.EnergyDistance == km &&
			(p.Consumption == nil || (km >= 1 && p.Consumption.precise(10)))
	default:
		return false
	}
}

func (p *progressReader) serve(w http.ResponseWriter, r *http.Request) {
	h := r.Header
	for name := range h {
		if name == "Origin" || strings.HasPrefix(name, "Sec-Fetch-") {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if strings.HasPrefix(name, "X-Drive-") && name != "X-Drive-Progress" && name != "X-Drive-Scope" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
	}
	scope := h.Get("X-Drive-Scope")
	if r.Method != http.MethodGet || r.ContentLength != 0 || len(r.TransferEncoding) != 0 ||
		len(h.Values("X-Drive-Progress")) != 1 || h.Get("X-Drive-Progress") != "1" ||
		len(h.Values("X-Drive-Scope")) != 1 || !hexSecret.MatchString(scope) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if scope != p.scope {
		w.WriteHeader(http.StatusConflict)
		return
	}
	raw, err := p.read(r.Context())
	if err != nil {
		reportError(w, err)
		return
	}
	var reply struct {
		Drive *currentDrive `json:"currentDrive"`
	}
	if raw != nil {
		reply.Drive = new(currentDrive)
		if !reply.Drive.decode(raw) {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
	}
	data, err := json.Marshal(reply)
	if err != nil || len(data) > maxProgress {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("X-Drive-Progress", "1")
	w.Header().Set("X-Drive-Scope", scope)
	w.Write(data)
}
