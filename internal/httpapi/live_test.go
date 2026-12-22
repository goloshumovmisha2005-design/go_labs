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

func liveCode(t *testing.T, ts *httptest.Server, method, path, token string, body []byte) int {
	t.Helper()
	req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, resp.Body)
	return resp.StatusCode
}

func TestServerLiveCodes(t *testing.T) {
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{})
	ts := httptest.NewServer(h)
	defer ts.Close()

	valid := []byte(`{"id":"evt-1","kind":"auth","severity":2,"message":"m"}`)
	checks := []struct {
		name   string
		method string
		path   string
		token  string
		body   []byte
		want   int
	}{
		{"healthz", "GET", "/healthz", "", nil, 200},
		{"readyz", "GET", "/readyz", "", nil, 200},
		{"events_no_auth", "POST", "/v1/events", "", valid, 401},
		{"events_reader", "POST", "/v1/events", "reader-token", valid, 403},
		{"events_operator", "POST", "/v1/events", "operator-token", valid, 200},
		{"not_found", "GET", "/nope", "", nil, 404},
	}
	for _, c := range checks {
		got := liveCode(t, ts, c.method, c.path, c.token, c.body)
		fmt.Printf("%s=%d\n", c.name, got)
		if got != c.want {
			t.Fatalf("%s=%d want %d", c.name, got, c.want)
		}
	}
}
