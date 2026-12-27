package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

type mapRoundTrip func(*http.Request) (*http.Response, error)

func (f mapRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestMobileMapReads(t *testing.T) {
	if mobileMapTransport.Proxy != nil || !mobileMapTransport.DisableCompression {
		t.Fatal("map requests must go directly to the internal service")
	}
	for _, tc := range []struct{ target, media, accept, data string }{
		{"/?locale=en", "text/html", "text/html", strings.Repeat("x", 1<<20)},
		{"/drive/1/gpx", "application/xml", "application/xml, text/html", "<gpx/>"},
		{"/drive/2147483647/gpx", "application/xml", "application/xml, text/html", "<gpx/>"},
	} {
		r := httptest.NewRequest("GET", tc.target, nil)
		r.Host = "mobile.example.test"
		for _, key := range []string{"Accept", "Cookie", "Authorization", "Cf-Access-Jwt-Assertion", "Range", "X-Forwarded-Host"} {
			r.Header.Set(key, "private")
		}
		w := httptest.NewRecorder()
		forwardMobileMap(w, r, mapRoundTrip(func(req *http.Request) (*http.Response, error) {
			deadline, ok := req.Context().Deadline()
			if !ok || time.Until(deadline) > 10*time.Second || req.Method != "GET" || req.Body != nil ||
				req.URL.String() != "http://teslamate:4000"+tc.target || req.Host != "teslamate:4000" ||
				len(req.Header) != 1 || req.Header.Get("Accept") != tc.accept {
				t.Fatal("unexpected outgoing map request")
			}
			return &http.Response{StatusCode: 200, ContentLength: int64(len(tc.data)), Body: io.NopCloser(strings.NewReader(tc.data)),
				Header: http.Header{"Content-Type": {tc.media + "; charset=utf-8"}, "Set-Cookie": {"private"}, "Cache-Control": {"public"}}}, nil
		}))
		if w.Code != 200 || w.Body.String() != tc.data || w.Header().Get("Content-Type") != tc.media ||
			w.Header().Get("Set-Cookie") != "" || w.Header().Get("Cache-Control") != "private, no-store" ||
			w.Header().Get("X-Content-Type-Options") != "nosniff" || w.Header().Get("Content-Security-Policy") == "" {
			t.Fatal("unexpected map response", tc.target)
		}
	}
}

func TestMobileMapRejectsOtherRequests(t *testing.T) {
	reject := func(r *http.Request, code int) {
		t.Helper()
		w := httptest.NewRecorder()
		forwardMobileMap(w, r, mapRoundTrip(func(*http.Request) (*http.Response, error) {
			t.Fatal("forwarded an invalid request")
			return nil, nil
		}))
		if w.Code != code || w.Body.Len() != 0 || w.Header().Get("Cache-Control") != "private, no-store" {
			t.Errorf("%s %s got %d", r.Method, r.RequestURI, w.Code)
		}
	}
	for _, target := range []string{"/", "/?locale=fr", "/?locale=en&x=1", "//other.test/?locale=en", "http://other.test/?locale=en",
		"/drive/0/gpx", "/drive/-1/gpx", "/drive/+1/gpx", "/drive/01/gpx", "/drive/2147483648/gpx", "/drive/%31/gpx",
		"/drive/1/gpx?", "/drive/1/gpx?x=1", "/drive/1/gpx/", "/drive/1%2fgpx", "/drive/../gpx", "/mobile/v1/snapshot"} {
		reject(httptest.NewRequest("GET", target, nil), 404)
	}
	for _, method := range []string{"POST", "HEAD", "PATCH", "OPTIONS"} {
		reject(httptest.NewRequest(method, "/?locale=en", nil), 405)
	}
	reject(httptest.NewRequest("GET", "/drive/1/gpx", strings.NewReader("body")), 400)
	r := httptest.NewRequest("GET", "/?locale=en", nil)
	r.TransferEncoding = []string{"chunked"}
	reject(r, 400)
}

func TestMobileMapUpstreamFailures(t *testing.T) {
	for _, tc := range []struct {
		target, media, encoding string
		status                  int
		length                  int64
		size                    int
	}{
		{"/?locale=en", "text/html", "", 0, -1, 1},
		{"/?locale=en", "text/html", "", 302, -1, 1},
		{"/?locale=en", "text/html", "", 401, -1, 1},
		{"/?locale=en", "text/html", "gzip", 200, -1, 1},
		{"/?locale=en", "application/xml", "", 200, -1, 1},
		{"/?locale=en", "text/html", "", 200, -1, 1<<20 + 1},
		{"/drive/1/gpx", "text/html", "", 200, -1, 1},
		{"/drive/1/gpx", "application/xml", "", 200, 16<<20 + 1, 1},
		{"/drive/1/gpx", "application/xml", "", 200, -1, 16<<20 + 1},
		{"/drive/1/gpx", "application/xml", "", 200, 10, 9},
	} {
		w := httptest.NewRecorder()
		calls := 0
		forwardMobileMap(w, httptest.NewRequest("GET", tc.target, nil), mapRoundTrip(func(*http.Request) (*http.Response, error) {
			calls++
			if tc.status == 0 {
				return nil, context.DeadlineExceeded
			}
			h := http.Header{"Content-Type": {tc.media}, "Location": {"https://other.test/"}, "Set-Cookie": {"private"}}
			if tc.encoding != "" {
				h.Set("Content-Encoding", tc.encoding)
			}
			return &http.Response{StatusCode: tc.status, Header: h, ContentLength: tc.length,
				Body: io.NopCloser(strings.NewReader(strings.Repeat("x", tc.size)))}, nil
		}))
		if calls != 1 || w.Code != 502 || w.Body.Len() != 0 || w.Header().Get("Cache-Control") != "private, no-store" ||
			w.Header().Get("Location") != "" || w.Header().Get("Set-Cookie") != "" {
			t.Errorf("unexpected response for %+v", tc)
		}
	}
}
