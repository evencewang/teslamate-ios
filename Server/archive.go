package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"strconv"
)

const maxArchivePage = 128 * 1024

type archiveReader struct {
	emailDigest string
	snapshot    func(context.Context) ([]byte, string, error)
	read        func(context.Context, int64) ([]byte, error)
	progress    *progressReader
	advice      http.HandlerFunc
	engine      *consumptionEngine
	library     *reportLibrary
	analysis    bool
	reanalyze   bool
}

func configuredArchive(db *sql.DB) *archiveReader {
	owner := os.Getenv("DRIVE_ARCHIVE_OWNER")
	if os.Getenv("DRIVE_ARCHIVE") != "1" || !hexSecret.MatchString(owner) {
		return nil
	}
	a := &archiveReader{emailDigest: owner, analysis: os.Getenv("DRIVE_ANALYSIS") == "1" && os.Getenv("BEDROCK_MODEL") == "global.anthropic.claude-sonnet-5-5"}
	a.reanalyze = a.analysis && os.Getenv("DRIVE_ANALYSIS_REFRESH") == "1"
	a.engine = configuredEngine(db)
	a.progress = configuredProgress(db)
	if os.Getenv("DRIVE_SAVED_REPORTS") == "1" {
		a.library = configuredLibrary(db, owner)
		// Never silently fall back to unsaved generation on a broken opt-in.
		if a.library == nil || a.engine == nil {
			a.analysis, a.reanalyze = false, false
		}
	}
	a.advice = configuredAdvice(db, a.analysis, a.reanalyze, a.engine, a.library)
	a.snapshot = func(ctx context.Context) ([]byte, string, error) {
		var payload []byte
		var scope string
		err := db.QueryRowContext(ctx, "SELECT payload, scope FROM atrium_mobile.snapshot CROSS JOIN atrium_mobile.archive_scope").Scan(&payload, &scope)
		return payload, scope, err
	}
	a.read = func(ctx context.Context, offset int64) ([]byte, error) {
		var payload []byte
		err := db.QueryRowContext(ctx, "SELECT payload FROM atrium_mobile.archive_pages WHERE page_offset = $1", offset).Scan(&payload)
		return payload, err
	}
	return a
}

func (a *archiveReader) page(ctx context.Context, w http.ResponseWriter, offsets []string) {
	offset, err := strconv.ParseInt(offsets[0], 10, 64)
	if len(offsets) != 1 || err != nil || offset < 0 || offset%256 != 0 || strconv.FormatInt(offset, 10) != offsets[0] {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	result, err := a.read(ctx, offset)
	var page struct{ Scope string }
	if err != nil || len(result) > maxArchivePage || json.Unmarshal(result, &page) != nil || !hexSecret.MatchString(page.Scope) {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(result)
}
