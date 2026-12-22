package httpapi_test

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"example.org/auguard/internal/httpapi"
)

func liveCode(t *testing.T, ts *httptest.Server, method, path string, body []byte) int {
	t.Helper()
	req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode
}

func TestServerLiveCodes(t *testing.T) {
	ready := httpapi.NewServer(&fakeIngestor{}, fakeReadiness{ready: true})
	ts := httptest.NewServer(ready.Handler())
	defer ts.Close()

	valid := []byte(`{"id":"demo_1","kind":"auth","severity":2,"message":"m"}`)
	unknownField := []byte(`{"id":"a","kind":"auth","severity":1,"message":"m","role":"x"}`)
	broken := []byte(`{broken`)
	validation := []byte(`{"id":"a","kind":"auth","severity":11,"message":"m"}`)
	big := bytes.Repeat([]byte("a"), int(httpapi.MaxBodyBytes)+1)

	checks := []struct {
		name   string
		method string
		path   string
		body   []byte
		want   int
	}{
		{"healthz", http.MethodGet, "/healthz", nil, http.StatusOK},
		{"readyz", http.MethodGet, "/readyz", nil, http.StatusOK},
		{"post_valid", http.MethodPost, "/v1/events", valid, http.StatusOK},
		{"post_unknown_field", http.MethodPost, "/v1/events", unknownField, http.StatusBadRequest},
		{"post_broken_json", http.MethodPost, "/v1/events", broken, http.StatusBadRequest},
		{"post_validation", http.MethodPost, "/v1/events", validation, http.StatusUnprocessableEntity},
		{"post_too_large", http.MethodPost, "/v1/events", big, http.StatusRequestEntityTooLarge},
		{"method_not_allowed", http.MethodPut, "/v1/events", []byte(`{}`), http.StatusMethodNotAllowed},
		{"not_found", http.MethodGet, "/nope", nil, http.StatusNotFound},
	}
	for _, c := range checks {
		got := liveCode(t, ts, c.method, c.path, c.body)
		fmt.Printf("%s=%d\n", c.name, got)
		if got != c.want {
			t.Fatalf("%s=%d want %d", c.name, got, c.want)
		}
	}

	notReady := httpapi.NewServer(&fakeIngestor{}, fakeReadiness{ready: false})
	tsNotReady := httptest.NewServer(notReady.Handler())
	defer tsNotReady.Close()
	got := liveCode(t, tsNotReady, http.MethodPost, "/v1/events", valid)
	fmt.Printf("not_ready=%d\n", got)
	if got != http.StatusServiceUnavailable {
		t.Fatalf("not_ready=%d want 503", got)
	}
}
