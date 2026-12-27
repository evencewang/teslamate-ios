package main

import (
	"context"
	"io"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"time"
)

var mobileMapTransport = &http.Transport{
	DisableKeepAlives:      true,
	DisableCompression:     true,
	MaxResponseHeaderBytes: 16 << 10,
}

// The mobile endpoint checks owner authorization before dispatching either map read.
func mobileMap(w http.ResponseWriter, r *http.Request) {
	forwardMobileMap(w, r, mobileMapTransport)
}

func forwardMobileMap(w http.ResponseWriter, r *http.Request, transport http.RoundTripper) {
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'; sandbox")
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	target := r.URL.RequestURI()
	if target != r.RequestURI {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	media, accept, limit := "text/html", "text/html", int64(1<<20)
	if target != "/?locale=en" {
		raw := strings.TrimSuffix(strings.TrimPrefix(target, "/drive/"), "/gpx")
		id, err := strconv.ParseInt(raw, 10, 32)
		if err != nil || id < 1 || target != "/drive/"+strconv.FormatInt(id, 10)+"/gpx" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		// TeslaMate's GPX export also requires HTML in Accept.
		media, accept, limit = "application/xml", "application/xml, text/html", 16<<20
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://teslamate:4000"+target, nil)
	if err != nil {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	req.Header.Set("Accept", accept)
	res, err := transport.RoundTrip(req) // One request, no redirects or cookie jar.
	if err != nil {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	defer res.Body.Close()
	got, _, err := mime.ParseMediaType(res.Header.Get("Content-Type"))
	if res.StatusCode != http.StatusOK || len(res.Header.Values("Content-Type")) != 1 || err != nil || got != media ||
		len(res.Header.Values("Content-Encoding")) != 0 || res.ContentLength > limit {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil || len(data) == 0 || int64(len(data)) > limit || (res.ContentLength >= 0 && int64(len(data)) != res.ContentLength) {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	w.Header().Set("Content-Type", media)
	w.Write(data)
}
