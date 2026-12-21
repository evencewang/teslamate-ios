package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Only the mounted directory is writable. The owner and the independently
// pinned car select a namespace. No client-provided value becomes a path.
type reportLibrary struct {
	dir, prefix, scope string
	current            func(context.Context) (string, error)
}

func configuredLibrary(db *sql.DB, owner string) *reportLibrary {
	car, err := strconv.ParseInt(os.Getenv("MCP_REPORT_CAR_ID"), 10, 16)
	if err != nil || car < 1 || !hexSecret.MatchString(owner) {
		return nil
	}
	return newLibrary("/var/lib/drive/reports", owner, carScope(car), func(ctx context.Context) (string, error) {
		var scope string
		err := db.QueryRowContext(ctx, "SELECT scope FROM atrium_mobile.archive_scope").Scan(&scope)
		return scope, err
	})
}

func newLibrary(dir, owner, scope string, current func(context.Context) (string, error)) *reportLibrary {
	return &reportLibrary{dir: dir, prefix: savedHash([]byte(owner+scope)) + "-", scope: scope, current: current}
}

const libraryPageSize = 12
const maxSavedSize = 8192

var savedID = regexp.MustCompile("^[1-9][0-9]{18}$")
var savedName = regexp.MustCompile("^([1-9][0-9]{18})-([0-9a-f]{64})-([0-9a-f]{64})[.]json$")

type savedReport struct {
	ID     string       `json:"id"`
	Result adviceResult `json:"result"`
}

type libraryPage struct {
	Items  []savedReport `json:"items"`
	More   bool          `json:"more"`
	newest int64
}

func savedHash(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// Include the eligibility-filtered focus. Some coverage counts affect that
// decision without appearing in the phone's rounded figures.
func analysisKey(report *engineReport, input adviceInput) string {
	data, err := json.Marshal([]any{report, input.evidence.frequency, input.evidence.focus})
	if err != nil {
		return ""
	}
	return savedHash(data)
}

func (l *reportLibrary) files() ([]os.DirEntry, error) {
	info, err := os.Lstat(l.dir)
	if err != nil || !info.IsDir() || info.Mode().Perm() != 0700 {
		return nil, unavailable
	}
	return os.ReadDir(l.dir)
}

// Check for a read-only or full volume before incurring inference charges.
func (l *reportLibrary) prepare() (*os.File, error) {
	dir, err := os.Open(l.dir)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	f, err := os.CreateTemp(l.dir, ".pending-")
	if err != nil {
		return nil, err
	}
	if _, err := f.Write(make([]byte, maxSavedSize)); err != nil || f.Sync() != nil || dir.Sync() != nil {
		discardPending(f)
		return nil, unavailable
	}
	return f, nil
}

func discardPending(f *os.File) {
	f.Close()
	os.Remove(f.Name())
}

// The advice handler serializes writers. Keep the cursor increasing across
// restarts and clock corrections. Only complete, synced files become visible.
func (l *reportLibrary) save(f *os.File, newest int64, key string, result adviceResult) (string, error) {
	id := strconv.FormatInt(max(time.Now().UnixNano(), newest+1), 10)
	if !savedID.MatchString(id) || !hexSecret.MatchString(key) || result.Report == nil ||
		result.Start != result.Report.Start || result.Summary == "" || result.Detail == "" {
		return "", unavailable
	}
	data, err := json.Marshal(savedReport{id, result})
	if err != nil || len(data) > maxSavedSize {
		return "", unavailable
	}
	stem := l.prefix + id + "-" + key + "-"
	name := stem + savedHash(append([]byte(stem), data...)) + ".json"
	dir, err := os.Open(l.dir)
	if err != nil {
		return "", err
	}
	defer dir.Close()
	path := filepath.Join(l.dir, name)
	if _, err = f.WriteAt(data, 0); err != nil || f.Truncate(int64(len(data))) != nil || f.Sync() != nil ||
		os.Link(f.Name(), path) != nil {
		return "", unavailable
	}
	if dir.Sync() != nil {
		os.Remove(path)
		return "", unavailable
	}
	return id, nil
}

// Recover the numeric representation emitted by reportMetric.MarshalJSON.
func (m *reportMetric) UnmarshalJSON(data []byte) error {
	*m = reportMetric{}
	if string(data) == "null" {
		return nil
	}
	m.Valid = true
	return json.Unmarshal(data, &m.Float64)
}

func (l *reportLibrary) read(name string, parts []string) (savedReport, error) {
	var item savedReport
	f, err := os.Open(filepath.Join(l.dir, name))
	if err != nil {
		return item, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 || info.Size() > maxSavedSize {
		return item, unavailable
	}
	data, err := io.ReadAll(io.LimitReader(f, maxSavedSize+1))
	stem := l.prefix + parts[1] + "-" + parts[2] + "-"
	if err != nil || len(data) > maxSavedSize || savedHash(append([]byte(stem), data...)) != parts[3] ||
		json.Unmarshal(data, &item) != nil || item.ID != parts[1] || item.Result.Report == nil ||
		item.Result.Report.Start != item.Result.Start || item.Result.Summary == "" || item.Result.Detail == "" {
		return savedReport{}, unavailable
	}
	return item, nil
}

// ReadDir sorts by name, so an exclusive timestamp cursor stays stable if a
// new version arrives while browsing. A key lookup reads only one matching file.
func (l *reportLibrary) page(before, key string) (libraryPage, error) {
	page := libraryPage{Items: []savedReport{}}
	entries, err := l.files()
	if err != nil {
		return page, err
	}
	for i := len(entries) - 1; i >= 0; i-- {
		entry := entries[i]
		name, ok := strings.CutPrefix(entry.Name(), l.prefix)
		if !ok {
			continue
		}
		parts := savedName.FindStringSubmatch(name)
		if parts == nil {
			continue
		}
		if page.newest == 0 {
			page.newest, err = strconv.ParseInt(parts[1], 10, 64)
			if err != nil {
				return page, unavailable
			}
		}
		if (before != "" && parts[1] >= before) || (key != "" && parts[2] != key) {
			continue
		}
		if len(page.Items) == libraryPageSize {
			page.More = true
			break
		}
		if !entry.Type().IsRegular() {
			return page, unavailable
		}
		item, err := l.read(entry.Name(), parts)
		if err != nil {
			return page, err
		}
		page.Items = append(page.Items, item)
		if key != "" {
			break
		}
	}
	return page, nil
}

func (l *reportLibrary) serve(w http.ResponseWriter, r *http.Request) {
	h := r.Header
	before := h.Get("X-Drive-Saved")
	if r.Method != http.MethodGet || r.ContentLength != 0 || len(h.Values("X-Drive-Saved")) != 1 ||
		len(h.Values("X-Drive-Scope")) != 1 || !hexSecret.MatchString(h.Get("X-Drive-Scope")) ||
		(before != "first" && !savedID.MatchString(before)) {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	for name := range h {
		name = strings.ToLower(name)
		if strings.HasPrefix(name, "x-drive-") && name != "x-drive-saved" && name != "x-drive-scope" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
	}
	scope, err := l.current(r.Context())
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	if scope != l.scope || scope != h.Get("X-Drive-Scope") {
		w.WriteHeader(http.StatusConflict)
		return
	}
	if before == "first" {
		before = ""
	}
	page, err := l.page(before, "")
	if err != nil {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("X-Drive-Scope", scope)
	w.Header().Set("X-Drive-Saved", "1")
	json.NewEncoder(w).Encode(page)
}
