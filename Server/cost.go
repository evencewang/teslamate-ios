package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"strings"

	"github.com/coreos/go-oidc/v3/oidc"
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

func (e *costEditor) allowed(token *oidc.IDToken) bool {
	if e == nil {
		return false
	}
	var claims struct{ Type, Email string }
	if token.Claims(&claims) != nil || claims.Type != "app" || claims.Email == "" {
		return false
	}
	sum := sha256.Sum256([]byte(strings.ToLower(claims.Email)))
	return hex.EncodeToString(sum[:]) == e.emailDigest
}

func (e *costEditor) patch(ctx context.Context, w http.ResponseWriter, r *http.Request) {
	// Native calls only. Reject browser origins and never enable cross-origin preflight.
	if r.Header.Get("Content-Type") != "application/json" || r.Header.Get("X-Drive-Cost") != "CAD" ||
		r.Header.Get("Origin") != "" || r.Header.Get("Sec-Fetch-Site") != "" {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	var change struct {
		ID       int32           `json:"chargeID"`
		Start    int64           `json:"startMicros"`
		Previous json.RawMessage `json:"previousCents"`
		Total    *int32          `json:"totalCents"`
	}
	var previous *int64
	body := json.NewDecoder(http.MaxBytesReader(w, r.Body, 512))
	body.DisallowUnknownFields()
	if body.Decode(&change) != nil || body.Decode(new(any)) != io.EOF || change.ID < 1 || change.Start < 1 ||
		change.Total == nil || *change.Total < 0 || *change.Total > 999999 ||
		json.Unmarshal(change.Previous, &previous) != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	saved, err := e.save(ctx, change.ID, change.Start, previous, *change.Total)
	switch {
	case err != nil:
		w.WriteHeader(http.StatusServiceUnavailable)
	case !saved:
		w.WriteHeader(http.StatusConflict)
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}
