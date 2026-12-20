package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"syscall"
	"testing"
)

const statusBase = `{"controlsCarID":7,"state":"online","recordedAt":123}`

func statusFixture(t *testing.T, body string) *statusReader {
	t.Helper()
	name := filepath.Join(t.TempDir(), "status")
	if err := os.WriteFile(name, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
	return &statusReader{file: name}
}

func TestStatusAccess(t *testing.T) {
	const owner = "reader@example.test"
	digest := fmt.Sprintf("%x", sha256.Sum256([]byte(owner)))
	for _, setting := range []string{"", "invalid"} {
		t.Setenv("CF_STATUS_EMAIL_SHA256", setting)
		if configuredStatus() != nil {
			t.Fatal("status should be disabled")
		}
	}
	t.Setenv("CF_STATUS_EMAIL_SHA256", digest)
	reader := configuredStatus()
	if reader == nil || reader.emailDigest != digest || reader.file != "/run/vehicle/status" {
		t.Fatal("missing status configuration")
	}
	reader.file = statusFixture(t, `{"carID":7,"locked":false}`).file
	verifier, token := accessAssertions(t)
	read := func(context.Context) ([]byte, error) { return []byte(statusBase), nil }
	editor := &costEditor{emailDigest: fmt.Sprintf("%x", sha256.Sum256([]byte("editor@example.test")))}
	for _, tc := range []struct {
		token  string
		editor *costEditor
		reader *statusReader
		status bool
		cost   bool
	}{
		{token("Reader@example.test", "app"), nil, reader, true, false},
		{token(owner, "app"), editor, reader, true, false},
		{token(owner, "app"), nil, nil, false, false},
		{token(owner, "org"), nil, reader, false, false},
		{token("", "app"), nil, reader, false, false},
		{token("editor@example.test", "app"), editor, reader, false, true},
	} {
		req := httptest.NewRequest("GET", path, nil)
		req.Header.Set("Cf-Access-Jwt-Assertion", tc.token)
		res := httptest.NewRecorder()
		endpoint(verifier, read, tc.editor, tc.reader, nil)(res, req)
		hasStatus := strings.Contains(res.Body.String(), `"status":{"locked":false}`)
		if res.Code != 200 || hasStatus != tc.status || (res.Header().Get("X-Drive-Cost") == "CAD") != tc.cost ||
			res.Header().Get("Cache-Control") != "private, no-store" || (!tc.status && res.Body.String() != statusBase) {
			t.Error("status access and cost editing must be independent")
		}
	}
}

func TestStatusProjection(t *testing.T) {
	const closed = `"driverFront":false,"driverRear":false,"passengerFront":false,"passengerRear":false`
	for _, tc := range []struct{ input, want string }{
		{`"state":"suspended","locked":false,"doorsOpen":true,"frunkOpen":false,"trunkOpen":true,"climateOn":false,"pluggedIn":true,"feedAt":9400`,
			`"state":"suspended","locked":false,"doorsOpen":true,"frunkOpen":false,"trunkOpen":true,"climateOn":false,"pluggedIn":true,"feedAt":9400`},
		{`"state":"asleep","locked":true,"feedAt":9399`, `"state":"asleep","locked":true`},
		{`"state":null,"locked":null,"windowsOpen":true,"feedAt":null`, `"windowsOpen":true`},
		{`"windowsOpen":false,` + closed, `"windowsOpen":false,` + closed},
		{closed, closed},
		{`"windowsOpen":false,"driverFront":null,"driverRear":false`, `"driverRear":false`},
		{`"windowsOpen":false,"passengerRear":true`, `"windowsOpen":true,"passengerRear":true`},
		{`"driverFront":true`, `"windowsOpen":true,"driverFront":true`},
		{`"windowsOpen":true,` + closed, `"windowsOpen":true,` + closed},
	} {
		r := statusFixture(t, `{"carID":7,`+tc.input+`}`)
		var got, want map[string]any
		if json.Unmarshal(r.attach([]byte(statusBase), 10000), &got) != nil ||
			json.Unmarshal([]byte(`{"controlsCarID":7,"state":"online","recordedAt":123,"status":{`+tc.want+`}}`), &want) != nil ||
			!reflect.DeepEqual(got, want) {
			t.Errorf("unexpected projection for %s: %v", tc.input, got)
		}
	}
}

func TestStatusFailsClosed(t *testing.T) {
	for _, bad := range []string{
		"", "[]", `{"carID":7,"locked":true}{}`, `{"carID":7,"locked":1}`, `{"carID":7,"locked":"false"}`,
		`{"carID":7,"state":"invalid"}`, `{"carID":7,"state":"online","extra":true}`, `{"carID":7,"LOCKED":true}`,
		`{"carID":7,"locked":true,"locked":false}`, `{"carID":8,"carID":7,"locked":true}`, `{"carID":8,"locked":true}`,
		`{"locked":true}`, `{"carID":0,"locked":true}`, `{"carID":2147483648,"locked":true}`,
		`{"carID":7,"locked":false,"feedAt":0}`, `{"carID":7,"locked":true,"feedAt":10001}`,
		`{"carID":7,"locked":false,"feedAt":100.1}`, `{"carID":7,"windowsOpen":false}`,
		`{"carID":7,"locked":true}` + strings.Repeat(" ", maxStatusFile),
	} {
		if got := statusFixture(t, bad).attach([]byte(statusBase), 10000); string(got) != statusBase {
			t.Errorf("accepted invalid or empty status %s", bad)
		}
	}
	r := statusFixture(t, `{"carID":7,"locked":true}`)
	full := `{"controlsCarID":7,"padding":""}`
	full = strings.Replace(full, `""`, `"`+strings.Repeat("x", maxSnapshot-len(full))+`"`, 1)
	for _, base := range []string{`{}`, `{"controlsCarID":null}`, `{"controlsCarID":8}`, full} {
		if got := r.attach([]byte(base), 10000); string(got) != base {
			t.Fatal("missing car binding or exceeded payload budget")
		}
	}
	dir := t.TempDir()
	link, pipe := filepath.Join(dir, "link"), filepath.Join(dir, "pipe")
	if err := os.Symlink(r.file, link); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(pipe, 0600); err != nil {
		t.Fatal(err)
	}
	for _, file := range []string{dir, link, pipe, filepath.Join(dir, "missing")} {
		r.file = file
		if got := r.attach([]byte(statusBase), 10000); string(got) != statusBase {
			t.Fatal("unexpected status from missing or non-regular file")
		}
	}
}
