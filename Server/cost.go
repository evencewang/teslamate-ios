package main

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
)

type costEditor struct {
	emailDigest string
	save        func(ctx context.Context, id int32, start int64, previous *int64, cents int32) (bool, error)
}

func configuredEditor() *costEditor {
	digest := os.Getenv("CF_COST_EMAIL_SHA256")
	if digest == "" {
		return nil
	}
	if !hexSecret.MatchString(digest) {
		log.Fatal("Invalid cost identity")
	}
	writer := database("drive_cost_writer", "cost-password")
	writer.SetMaxOpenConns(1)
	return &costEditor{digest, func(ctx context.Context, id int32, start int64, previous *int64, cents int32) (bool, error) {
		var saved bool
		err := writer.QueryRowContext(ctx, "SELECT atrium_cost.save($1,$2,$3,$4)", id, start, previous, cents).Scan(&saved)
		return saved, err
	}}
}

func (e *costEditor) patch(ctx context.Context, w http.ResponseWriter, r *http.Request) {
	// Native calls only. Reject browser origins and never enable cross-origin preflight.
	if len(r.Header.Values("Content-Type")) != 1 || r.Header.Get("Content-Type") != "application/json" ||
		len(r.Header.Values("X-Drive-Cost")) != 1 || r.Header.Get("X-Drive-Cost") != "CAD" ||
		len(r.Header.Values("Origin")) != 0 || len(r.Header.Values("Sec-Fetch-Site")) != 0 {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	var id, total int32
	var start int64
	var rawPrevious json.RawMessage
	var previous *int64
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 512))
	if err != nil || !reportFields(body, map[string]any{
		"chargeID": &id, "startMicros": &start, "previousCents": &rawPrevious, "totalCents": &total,
	}) || id < 1 || start < 1 || total < 0 || total > 999999 || json.Unmarshal(rawPrevious, &previous) != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	saved, err := e.save(ctx, id, start, previous, total)
	switch {
	case err != nil:
		w.WriteHeader(http.StatusServiceUnavailable)
	case !saved:
		w.WriteHeader(http.StatusConflict)
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}
