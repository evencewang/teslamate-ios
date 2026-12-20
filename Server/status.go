package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"syscall"
)

const maxStatusFile = 1024

type statusReader struct {
	emailDigest string
	file        string
}

func configuredStatus() *statusReader {
	digest := os.Getenv("CF_STATUS_EMAIL_SHA256")
	if !hexSecret.MatchString(digest) {
		return nil
	}
	return &statusReader{digest, "/run/vehicle/status"}
}

type vehicleStatus struct {
	State          *string `json:"state,omitempty"`
	Locked         *bool   `json:"locked,omitempty"`
	WindowsOpen    *bool   `json:"windowsOpen,omitempty"`
	DriverFront    *bool   `json:"driverFront,omitempty"`
	DriverRear     *bool   `json:"driverRear,omitempty"`
	PassengerFront *bool   `json:"passengerFront,omitempty"`
	PassengerRear  *bool   `json:"passengerRear,omitempty"`
	DoorsOpen      *bool   `json:"doorsOpen,omitempty"`
	FrunkOpen      *bool   `json:"frunkOpen,omitempty"`
	TrunkOpen      *bool   `json:"trunkOpen,omitempty"`
	ClimateOn      *bool   `json:"climateOn,omitempty"`
	PluggedIn      *bool   `json:"pluggedIn,omitempty"`
	FeedAt         *int64  `json:"feedAt,omitempty"`
}

// The status mount is read-only. Never follow a substituted link or wait on a FIFO.
func (r *statusReader) read(carID int32, now int64) *vehicleStatus {
	file, err := os.OpenFile(r.file, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > maxStatusFile {
		return nil
	}
	data, err := io.ReadAll(io.LimitReader(file, maxStatusFile+1))
	if err != nil || int64(len(data)) != info.Size() || !json.Valid(data) {
		return nil
	}

	// Consume each exact key once, rejecting duplicate or case-folded car IDs.
	var id int32
	var s vehicleStatus
	fields := map[string]any{
		"carID": &id, "state": &s.State, "locked": &s.Locked, "windowsOpen": &s.WindowsOpen,
		"driverFront": &s.DriverFront, "driverRear": &s.DriverRear,
		"passengerFront": &s.PassengerFront, "passengerRear": &s.PassengerRear,
		"doorsOpen": &s.DoorsOpen, "frunkOpen": &s.FrunkOpen, "trunkOpen": &s.TrunkOpen,
		"climateOn": &s.ClimateOn, "pluggedIn": &s.PluggedIn, "feedAt": &s.FeedAt,
	}
	d := json.NewDecoder(bytes.NewReader(data))
	if start, err := d.Token(); err != nil || start != json.Delim('{') {
		return nil
	}
	for d.More() {
		key, err := d.Token()
		name, ok := key.(string)
		if err != nil || !ok || fields[name] == nil || d.Decode(fields[name]) != nil {
			return nil
		}
		delete(fields, name)
	}
	if id < 1 || id != carID {
		return nil
	}
	if s.State != nil {
		switch *s.State {
		case "online", "asleep", "offline", "driving", "charging", "suspended", "updating", "unavailable":
		default:
			return nil
		}
	}
	// The logger signal ages independently of the retained vehicle readings.
	if s.FeedAt != nil {
		if *s.FeedAt < 1 || *s.FeedAt > now {
			return nil
		}
		if now-*s.FeedAt > 600 {
			s.FeedAt = nil
		}
	}
	s.WindowsOpen = s.windowReading()
	return &s
}

// Topics can arrive in any order. Only show closed when every topic agrees.
func (s *vehicleStatus) windowReading() *bool {
	result := s.WindowsOpen
	for _, open := range []*bool{s.WindowsOpen, s.DriverFront, s.DriverRear, s.PassengerFront, s.PassengerRear} {
		if open == nil {
			result = nil
		} else if *open {
			return open
		}
	}
	return result
}

func (r *statusReader) attach(base []byte, now int64) []byte {
	var snapshot map[string]json.RawMessage
	var carID int32
	if json.Unmarshal(base, &snapshot) != nil || json.Unmarshal(snapshot["controlsCarID"], &carID) != nil || carID < 1 {
		return base
	}
	status := r.read(carID, now)
	if status == nil || *status == (vehicleStatus{}) {
		return base
	}
	value, err := json.Marshal(status)
	if err != nil {
		return base
	}
	snapshot["status"] = value
	result, err := json.Marshal(snapshot)
	if err != nil || len(result) > maxSnapshot {
		return base
	}
	return result
}
