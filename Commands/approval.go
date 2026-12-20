package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"os"
	"strconv"
	"strings"
	"time"
)

type approvalKey struct {
	public *ecdsa.PublicKey
	id     string
}

func loadApprovalKey(path string) (approvalKey, error) {
	invalid := &commandError{code: "unavailable"}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0400 || info.Size() != 88 {
		return approvalKey{}, invalid
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return approvalKey{}, invalid
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(string(data))
	if err != nil || len(raw) != 65 {
		return approvalKey{}, invalid
	}
	pub, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), raw)
	if err != nil {
		return approvalKey{}, invalid
	}
	sum := sha256.Sum256(raw)
	return approvalKey{public: pub, id: base64.StdEncoding.EncodeToString(sum[:])}, nil
}

type intent struct {
	subject, nonce, operation, action string
	value                             int
	expires                           time.Time
}

// Challenges have no OAuth material. Only the final signed exchange can carry it.
func (r request) intent() (intent, bool) {
	i := intent{operation: r.Operation, action: r.Action}
	if r.Operation == "challenge" {
		if r.Nonce != "" || r.Signature != "" || r.State != "" || r.Code != "" {
			return intent{}, false
		}
		i.operation = r.Purpose
	} else if r.Purpose != "" || r.Nonce == "" || r.Signature == "" {
		return intent{}, false
	}
	if i.operation != "finish" && (r.State != "" || r.Code != "") {
		return intent{}, false
	}
	switch i.operation {
	case "command":
		if r.Value == nil || !validCommand(i.action, *r.Value) {
			return intent{}, false
		}
		i.value = *r.Value
	case "start", "finish", "disconnect":
		if i.action != "" || r.Value != nil {
			return intent{}, false
		}
		if r.Operation == "finish" && (!validCredential(r.State) || !validCredential(r.Code) || len(r.Code) > 4096) {
			return intent{}, false
		}
	default:
		return intent{}, false
	}
	return i, true
}

func (s *controls) challenge(subject string, i intent) intent {
	// Bind fresh randomness to the configured owner and target without sending
	// their identifiers to the phone. The challenge lives only in this process.
	sum := sha256.Sum256([]byte(rand.Text() + "\x00" + s.account.owner(subject)))
	i.subject = subject
	i.nonce = base64.RawURLEncoding.EncodeToString(sum[:])
	deadline := time.Now().Add(30 * time.Second)
	// Round down to the signed second without losing the monotonic deadline.
	i.expires = deadline.Add(-time.Duration(deadline.Nanosecond()))
	return i
}

// Both endpoints reconstruct these fields independently, including the API origin.
// All free-form OAuth input is represented by a digest, never embedded as fields.
func (s *controls) approvalMessage(i intent, r request) []byte {
	digest := "-"
	if i.operation == "finish" {
		sum := sha256.Sum256([]byte(r.State + "\x00" + r.Code))
		digest = base64.StdEncoding.EncodeToString(sum[:])
	}
	return []byte(strings.Join([]string{"Atrium Drive approval v1", s.host, s.domain, s.key.id,
		i.nonce, strconv.FormatInt(i.expires.Unix(), 10), strconv.Itoa(s.car), i.operation,
		i.action, strconv.Itoa(i.value), digest}, "\n"))
}

// Called with the command mutex held. Consume a matching challenge before any
// change to OAuth state, token refresh or interaction with Tesla.
func (s *controls) approve(subject string, r request, wanted intent) (intent, bool) {
	i := s.pending
	if i.nonce == "" || i.subject != subject || i.nonce != r.Nonce {
		return intent{}, false
	}
	s.pending = intent{}
	if i.operation != wanted.operation || i.action != wanted.action || i.value != wanted.value ||
		!time.Now().Before(i.expires) || len(r.Signature) > 96 || s.key.public == nil {
		return intent{}, false
	}
	sig, err := base64.StdEncoding.Strict().DecodeString(r.Signature)
	if err != nil || base64.StdEncoding.EncodeToString(sig) != r.Signature {
		return intent{}, false
	}
	digest := sha256.Sum256(s.approvalMessage(i, r))
	return i, ecdsa.VerifyASN1(s.key.public, digest[:], sig) && time.Now().Before(i.expires)
}
