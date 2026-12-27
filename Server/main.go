// The standard route validates Cloudflare Access. An optional mobile host has a separate issuer.
package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/evencewang/teslamate-ios/Mobile"
	_ "github.com/lib/pq"
)

const path = "/mobile/v1/snapshot"
const maxSnapshot = 32768

type readSnapshot func(context.Context) ([]byte, error)

func appIdentity(token *oidc.IDToken) string {
	var claims struct{ Type, Email string }
	if token.Claims(&claims) != nil || claims.Type != "app" || strings.TrimSpace(claims.Email) == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(strings.ToLower(claims.Email)))
	return hex.EncodeToString(sum[:])
}

func endpoint(verifier *oidc.IDTokenVerifier, read readSnapshot, editor *costEditor, status *statusReader, archive *archiveReader) http.HandlerFunc {
	adviceEnabled := archive != nil && archive.emailDigest != "" && archive.advice != nil
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "private, no-store")
		w.Header().Set("Vary", "X-Drive-Archive")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
		native := mobile.Authorized(r.Context())
		if native && (archive == nil || !hexSecret.MatchString(archive.emailDigest)) {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if native && r.URL.RequestURI() != path {
			mobileMap(w, r)
			return
		}
		if r.URL.RequestURI() != path {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		get := r.Method == http.MethodGet && r.ContentLength == 0
		patch := r.Method == http.MethodPatch && editor != nil
		report := r.Method == http.MethodPost && adviceEnabled && r.ContentLength == 0
		if !get && !patch && !report {
			allow := "GET"
			if editor != nil {
				allow += ", PATCH"
			}
			if adviceEnabled {
				allow += ", POST"
			}
			w.Header().Set("Allow", allow)
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		timeout := 8 * time.Second
		if report {
			timeout = 20 * time.Second
		}
		ctx, cancel := context.WithTimeout(r.Context(), timeout)
		defer cancel()
		var identity string
		var err error
		singleAssertion := native || len(r.Header.Values("Cf-Access-Jwt-Assertion")) == 1
		if native {
			identity = archive.emailDigest
		} else {
			token, verifyErr := verifier.Verify(ctx, r.Header.Get("Cf-Access-Jwt-Assertion"))
			if verifyErr != nil || token.Subject == "" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			identity = appIdentity(token)
		}
		canEdit := editor != nil && identity != "" && identity == editor.emailDigest
		canRead := archive != nil && identity != "" && archive.emailDigest == identity
		if len(r.Header.Values("X-Drive-Saved")) != 0 {
			if !canRead || archive.library == nil || !singleAssertion ||
				len(r.Header.Values("Origin")) != 0 || len(r.Header.Values("Sec-Fetch-Site")) != 0 {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			archive.library.serve(w, r.WithContext(ctx))
			return
		}
		if len(r.Header.Values("X-Drive-Progress")) != 0 {
			if !canRead || archive.progress == nil || !singleAssertion {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			archive.progress.serve(w, r.WithContext(ctx))
			return
		}
		offsets, periods := r.Header.Values("X-Drive-Archive"), r.Header.Values("X-Drive-Report")
		analysis := r.Header.Values("X-Drive-Analysis")
		revisions := r.Header.Values("X-Drive-Revision")
		reanalyze := r.Header.Values("X-Drive-Reanalyze")
		modes, starts := r.Header.Values("X-Drive-Consumption"), r.Header.Values("X-Drive-Start")
		if len(modes) > 0 || len(starts) > 0 {
			if !canRead || archive.engine == nil || len(r.Header.Values("Origin")) > 0 || len(r.Header.Values("Sec-Fetch-Site")) > 0 {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			if len(modes) != 1 || len(offsets) > 0 || len(revisions) != 1 || len(r.Header.Values("X-Drive-Cost")) > 0 {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			if get && len(starts) == 1 && len(periods)+len(analysis)+len(reanalyze) == 0 {
				archive.engine.serve(w, r.WithContext(ctx))
				return
			}
			if !report || (modes[0] != "1" && !(modes[0] == "saved" && archive.library != nil)) ||
				len(analysis) != 1 || len(starts) != 0 {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
		}
		if len(reanalyze) > 0 && (!report || len(analysis) != 1 || len(reanalyze) != 1 || reanalyze[0] != "1") {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if len(analysis) != len(revisions) || (len(offsets) > 0 && !get) || (len(periods) > 0 && !report) || (len(analysis) > 0 && !report) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if report {
			if !canRead || !singleAssertion || len(r.Header.Values("Origin")) > 0 || len(r.Header.Values("Sec-Fetch-Site")) > 0 {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			if (len(analysis) > 0 && (!archive.analysis || len(analysis) != 1)) || (len(reanalyze) > 0 && !archive.reanalyze) ||
				len(periods) != 1 || (periods[0] != "week" && periods[0] != "month" && periods[0] != "year") {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			archive.advice(w, r.WithContext(ctx))
			return
		}
		if len(offsets) > 0 {
			if !canRead {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			archive.page(ctx, w, offsets)
			return
		}
		if patch {
			if !canEdit || !singleAssertion {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			editor.patch(ctx, w, r)
			return
		}
		var result []byte
		var scope string
		if canRead {
			result, scope, err = archive.snapshot(ctx)
		} else {
			result, err = read(ctx)
		}
		if err != nil || (canRead && !hexSecret.MatchString(scope)) || len(result) > maxSnapshot || !json.Valid(result) {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		if status != nil && identity != "" && identity == status.emailDigest {
			result = status.attach(result, time.Now().Unix())
		}
		if canEdit {
			w.Header().Set("X-Drive-Cost", "CAD")
		}
		if canRead {
			w.Header().Set("X-Drive-Archive", "1")
			w.Header().Set("X-Drive-Scope", scope)
			if archive.library != nil && archive.library.scope == scope {
				w.Header().Set("X-Drive-Saved", "1")
			}
			if archive.progress != nil && archive.progress.scope == scope {
				w.Header().Set("X-Drive-Progress", "1")
			}
			if archive.engine != nil {
				w.Header().Set("X-Drive-Consumption", "1")
			}
			if adviceEnabled {
				w.Header().Set("X-Drive-Advice", "1")
				if archive.analysis {
					w.Header().Set("X-Drive-Analysis", "1")
					if archive.reanalyze {
						w.Header().Set("X-Drive-Reanalyze", "1")
					}
				}
			}
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write(result)
	}
}

var hexSecret = regexp.MustCompile("^[0-9a-f]{64}$")

func database(role, file string) *sql.DB {
	secret, err := os.ReadFile("/run/secrets/" + file)
	password := strings.TrimSpace(string(secret))
	if err != nil || !hexSecret.MatchString(password) {
		log.Fatal("Missing database secret")
	}
	db, err := sql.Open("postgres", "user="+role+" connect_timeout=3 password="+password)
	if err != nil {
		log.Fatal("Invalid database configuration")
	}
	db.SetMaxOpenConns(2)
	db.SetConnMaxIdleTime(time.Minute)
	return db
}

func main() {
	team, aud := os.Getenv("CF_ACCESS_TEAM"), os.Getenv("CF_ACCESS_AUD")
	if !regexp.MustCompile("^[a-z0-9][a-z0-9-]{0,62}$").MatchString(team) || aud == "" {
		log.Fatal("Access configuration required")
	}
	issuer := "https://" + team + ".cloudflareaccess.com"
	ctx := oidc.ClientContext(context.Background(), &http.Client{Timeout: 4 * time.Second})
	keys := oidc.NewRemoteKeySet(ctx, issuer+"/cdn-cgi/access/certs")
	verifier := oidc.NewVerifier(issuer, keys, &oidc.Config{ClientID: aud})
	db := database("drive_reader", "drive-password")
	read := func(ctx context.Context) ([]byte, error) {
		var payload []byte
		err := db.QueryRowContext(ctx, "SELECT payload FROM atrium_mobile.snapshot").Scan(&payload)
		return payload, err
	}
	server := http.Server{
		Addr: ":8080", Handler: mobile.Configure(endpoint(verifier, read, configuredEditor(), configuredStatus(), configuredArchive(db))), ErrorLog: log.New(io.Discard, "", 0),
		ReadTimeout: 5 * time.Second, WriteTimeout: 24 * time.Second, IdleTimeout: 30 * time.Second,
		MaxHeaderBytes: 32768,
	}
	if server.ListenAndServe() != nil {
		log.Fatal("HTTP service stopped")
	}
}
