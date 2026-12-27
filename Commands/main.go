// The optional command service runs separately from the TeslaMate reader.
// It has no database connection, generic proxy, background refresh or automatic wake.
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/evencewang/teslamate-ios/Mobile"
)

const path = "/mobile/v1/controls"

type account interface {
	owner(string) string
	start(string) (string, error)
	finish(context.Context, string, string, string) error
	access(context.Context, string) (string, error)
	disconnect(string) error
	linked(string) bool
}

type controls struct {
	verifier            *oidc.IDTokenVerifier
	owner, domain, host string
	mobileSubject       string
	key                 approvalKey
	car                 int
	account             account
	send                func(context.Context, string, string, int) error
	mu                  sync.Mutex
	pending             intent
	blockedUntil        time.Time
	wakeAfter           time.Time
	confirmed           bool
}

type request struct {
	Operation string `json:"op"`
	Purpose   string `json:"purpose,omitempty"`
	Signature string `json:"signature,omitempty"`
	Car       int    `json:"car"`
	State     string `json:"state,omitempty"`
	Code      string `json:"code,omitempty"`
	Action    string `json:"action,omitempty"`
	Value     *int   `json:"value,omitempty"`
	Nonce     string `json:"nonce,omitempty"`
}

type reply struct {
	Linked          bool   `json:"linked"`
	RequiresPairing bool   `json:"requiresPairing,omitempty"`
	WakeSupported   bool   `json:"wakeSupported,omitempty"`
	WakeRetryAfter  int    `json:"wakeRetryAfter,omitempty"`
	Domain          string `json:"domain"`
	KeyID           string `json:"keyID"`
	Expires         int64  `json:"expires,omitempty"`
	URL             string `json:"url,omitempty"`
	Nonce           string `json:"nonce,omitempty"`
	Error           string `json:"error,omitempty"`
	RetryAfter      int    `json:"retryAfter,omitempty"`
}

func (s *controls) ownerID(ctx context.Context, assertion string) string {
	token, err := s.verifier.Verify(ctx, assertion)
	if err != nil || token.Subject == "" {
		return ""
	}
	var user struct{ Type, Email string }
	if token.Claims(&user) != nil || user.Type != "app" || user.Email == "" {
		return ""
	}
	digest := sha256.Sum256([]byte(strings.ToLower(user.Email)))
	if hex.EncodeToString(digest[:]) != s.owner {
		return ""
	}
	return token.Subject
}

// Decode exact field names once. A later duplicate must never change the
// meaning of an operation and "status" accepts no command fields.
func (cmd *request) decode(body io.Reader) bool {
	d := json.NewDecoder(body)
	if begin, err := d.Token(); err != nil || begin != json.Delim('{') {
		return false
	}
	fields := map[string]any{
		"op": &cmd.Operation, "car": &cmd.Car, "purpose": &cmd.Purpose, "action": &cmd.Action, "value": &cmd.Value,
		"signature": &cmd.Signature, "nonce": &cmd.Nonce, "state": &cmd.State, "code": &cmd.Code,
	}
	count := 0
	for d.More() {
		token, err := d.Token()
		name, ok := token.(string)
		var raw json.RawMessage
		if err != nil || !ok || fields[name] == nil || d.Decode(&raw) != nil ||
			string(raw) == "null" || json.Unmarshal(raw, fields[name]) != nil {
			return false
		}
		delete(fields, name)
		count++
	}
	end, err := d.Token()
	return err == nil && end == json.Delim('}') && d.Decode(new(any)) == io.EOF &&
		cmd.Operation != "" && (cmd.Operation != "status" || count == 2)
}

func (s *controls) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if r.URL.RequestURI() != path {
		w.WriteHeader(404)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(405)
		return
	}
	if len(r.Header.Values("Content-Type")) != 1 || r.Header.Get("Content-Type") != "application/json" ||
		len(r.Header.Values("X-Drive-Controls")) != 1 || r.Header.Get("X-Drive-Controls") != "1" ||
		(!mobile.Authorized(r.Context()) && len(r.Header.Values("Cf-Access-Jwt-Assertion")) != 1) ||
		len(r.Header.Values("Origin")) != 0 || len(r.Header.Values("Sec-Fetch-Site")) != 0 {
		w.WriteHeader(403)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	subject := s.mobileSubject
	if !mobile.Authorized(ctx) {
		subject = s.ownerID(ctx, r.Header.Get("Cf-Access-Jwt-Assertion"))
	}
	if subject == "" || (s.mobileSubject != "" && subject != s.mobileSubject) {
		w.WriteHeader(403)
		return
	}
	var cmd request
	if !cmd.decode(http.MaxBytesReader(w, r.Body, 8192)) || cmd.Car != s.car || cmd.Car < 1 {
		w.WriteHeader(400)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	// Reject concurrent operations instead of queuing them behind a slow command.
	if !s.mu.TryLock() {
		w.WriteHeader(409)
		_ = json.NewEncoder(w).Encode(reply{Domain: s.domain, KeyID: s.key.id, Error: "busy"})
		return
	}
	defer s.mu.Unlock()
	result, err := s.run(ctx, subject, cmd)
	if err != nil {
		var problem *commandError
		if !errors.As(err, &problem) {
			problem = &commandError{code: "unavailable"}
		}
		result = reply{Domain: s.domain, KeyID: s.key.id, Error: problem.code, RetryAfter: problem.retryAfter}
		status := 409
		switch problem.code {
		case "billing":
			status = 402
		case "unpaired":
			s.confirmed = false
		case "rateLimited":
			status = 429
			if result.RetryAfter <= 0 {
				result.RetryAfter = 60
			}
			if time.Now().After(s.blockedUntil) {
				s.blockedUntil = time.Now().Add(time.Duration(result.RetryAfter) * time.Second)
			}
			w.Header().Set("Retry-After", strconv.Itoa(result.RetryAfter))
		}
		w.WriteHeader(status)
	}
	_ = json.NewEncoder(w).Encode(result)
}

func (s *controls) run(ctx context.Context, subject string, req request) (reply, error) {
	deny := func(code string) (reply, error) { return reply{}, &commandError{code: code} }
	purpose := req.Operation
	if purpose == "challenge" {
		purpose = req.Purpose
	}
	if req.Operation != "status" && purpose != "disconnect" && time.Now().Before(s.blockedUntil) {
		return reply{}, &commandError{code: "rateLimited", retryAfter: int(time.Until(s.blockedUntil).Seconds()) + 1}
	}
	result := reply{Domain: s.domain, KeyID: s.key.id}
	if req.Car != s.car || req.Car < 1 || subject == "" || s.key.public == nil {
		return deny("rejected")
	}
	var ticket intent
	if req.Operation != "status" {
		wanted, ok := req.intent()
		if !ok {
			return deny("rejected")
		}
		if (wanted.operation == "command" || wanted.operation == "disconnect") != s.account.linked(subject) {
			return deny("signIn")
		}
		if wanted.action == "wake" && time.Now().Before(s.wakeAfter) {
			return reply{}, &commandError{code: "wakePending", retryAfter: int(time.Until(s.wakeAfter).Seconds()) + 1}
		}
		if req.Operation == "challenge" {
			s.pending = s.challenge(subject, wanted)
			result.Nonce, result.Expires = s.pending.nonce, s.pending.expires.Unix()
		} else {
			ticket, ok = s.approve(subject, req, wanted)
			if !ok {
				return deny("expired")
			}
			if ctx.Err() != nil {
				return deny("unavailable")
			}
			var cancel context.CancelFunc
			ctx, cancel = context.WithDeadline(ctx, ticket.expires)
			defer cancel()
		}
	}
	switch req.Operation {
	case "status", "challenge":
		// Local state only. No Fleet calls or token refresh.
	case "start":
		link, err := s.account.start(subject)
		if err != nil {
			return reply{}, err
		}
		result.URL = link
	case "finish":
		if err := s.account.finish(ctx, subject, req.State, req.Code); err != nil {
			return reply{}, err
		}
		s.confirmed = false
	case "disconnect":
		if err := s.account.disconnect(subject); err != nil {
			return reply{}, err
		}
		s.confirmed = false
	case "command":
		token, err := s.account.access(ctx, subject)
		if err != nil {
			return reply{}, err
		}
		if !time.Now().Before(ticket.expires) {
			return deny("expired")
		}
		if token == "" || ctx.Err() != nil {
			return deny("unavailable")
		}
		err = s.send(ctx, token, ticket.action, ticket.value)
		var problem *commandError
		if ticket.action == "wake" && (err == nil || errors.As(err, &problem) && problem.code == "unconfirmed") {
			s.wakeAfter = time.Now().Add(time.Minute)
		}
		if err != nil {
			return reply{}, err
		}
		if ticket.action != "wake" {
			s.confirmed = true
		}
	default:
		return deny("rejected")
	}
	result.Linked = s.account.linked(subject)
	result.RequiresPairing = result.Linked && !s.confirmed
	result.WakeSupported = result.Linked
	if result.Linked && time.Now().Before(s.wakeAfter) {
		result.WakeRetryAfter = int(time.Until(s.wakeAfter).Seconds()) + 1
	}
	if time.Now().Before(s.blockedUntil) {
		result.RetryAfter = int(time.Until(s.blockedUntil).Seconds()) + 1
	}
	return result, nil
}

func secretPath(filename string) string {
	name := "/run/secrets/" + filename
	info, err := os.Lstat(name)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0400 || info.Size() > 4096 {
		log.Fatal("Invalid command file permissions")
	}
	return name
}

func secret(filename string) string {
	b, err := os.ReadFile(secretPath(filename))
	if err != nil || len(b) == 0 || len(b) > 4096 {
		log.Fatal("Incomplete command configuration")
	}
	return strings.TrimSpace(string(b))
}

func main() {
	team, aud := os.Getenv("CF_ACCESS_TEAM"), os.Getenv("CF_ACCESS_AUD")
	owner := os.Getenv("CF_CONTROL_EMAIL_SHA256")
	car, err := strconv.Atoi(secret("car-id"))
	if err != nil || car < 1 || !regexp.MustCompile("^[a-z0-9][a-z0-9-]{0,62}$").MatchString(team) ||
		aud == "" || !regexp.MustCompile("^[a-f0-9]{64}$").MatchString(owner) {
		log.Fatal("Invalid command configuration")
	}
	host := os.Getenv("CF_CONTROL_HOST")
	key, err := loadApprovalKey("/run/secrets/approval.pub")
	if err != nil || len(host) > 253 || !fleetCallback.MatchString("https://"+host+"/oauth/tesla/callback") {
		log.Fatal("Invalid command host or phone enrollment")
	}
	redirect := os.Getenv("FLEET_REDIRECT_URI")
	vin := secret("vehicle")
	auth, err := newFleetAuth(secret("client-id"), secret("client-secret"), redirect, "/state/token.json", vin, car, key.id)
	if err != nil {
		log.Fatal("Invalid OAuth configuration")
	}
	address, err := url.Parse(redirect)
	if err != nil {
		log.Fatal("Invalid callback")
	}
	send, err := newVehicleSender(vin, secretPath("private-key.pem"))
	if err != nil {
		log.Fatal("Invalid vehicle configuration")
	}
	issuer := "https://" + team + ".cloudflareaccess.com"
	ctx := oidc.ClientContext(context.Background(), &http.Client{Timeout: 4 * time.Second})
	keys := oidc.NewRemoteKeySet(ctx, issuer+"/cdn-cgi/access/certs")
	verifier := oidc.NewVerifier(issuer, keys, &oidc.Config{ClientID: aud})
	handler := &controls{verifier: verifier, owner: owner, host: host, key: key, domain: address.Hostname(), car: car, account: auth, send: send}
	if os.Getenv("DRIVE_MOBILE_HOST") != "" {
		// Both logins must resolve to the same previously approved Tesla grant.
		subject := secret("mobile-owner")
		if !regexp.MustCompile("^[a-f0-9-]{36}$").MatchString(subject) || (auth.link.Owner != "" && !auth.linked(subject)) {
			log.Fatal("Mobile owner does not match this installation")
		}
		handler.mobileSubject = subject
	}
	server := http.Server{Addr: ":8080", Handler: mobile.Configure(handler), ErrorLog: log.New(io.Discard, "", 0),
		ReadTimeout: 5 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 32768}
	if server.ListenAndServe() != nil {
		log.Fatal("Command service stopped")
	}
}
