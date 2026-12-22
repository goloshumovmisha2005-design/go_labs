package httpapi_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
)

type fakeIngestor struct {
	calls int
	err   error
}

func (f *fakeIngestor) Ingest(
	_ context.Context, e events.Event,
) (events.Decision, error) {
	f.calls++
	if f.err != nil {
		return events.Decision{}, f.err
	}
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "test_rule"}, nil
}

type fakeReadiness struct{ ready bool }

func (f fakeReadiness) Ready() bool { return f.ready }

func doRequest(
	t *testing.T,
	handler http.Handler,
	method, path string,
	body []byte,
	header http.Header,
) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, bytes.NewReader(body))
	for k, values := range header {
		for _, v := range values {
			req.Header.Add(k, v)
		}
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	return rec
}

func newReadyServer(t *testing.T) (*httpapi.Server, *fakeIngestor) {
	t.Helper()
	ing := &fakeIngestor{}
	return httpapi.NewServer(ing, fakeReadiness{ready: true}), ing
}

func TestValidEventReturnsDecisionAndOwnRequestID(t *testing.T) {
	srv, ing := newReadyServer(t)
	header := http.Header{}
	header.Set(httpapi.RequestIDHeader, "client-supplied")
	rec := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events",
		[]byte(`{"id":"demo_1","kind":"auth","severity":2,"message":"m"}`), header)

	if rec.Code != http.StatusOK {
		t.Fatalf("code=%d body=%s", rec.Code, rec.Body.String())
	}
	rid := rec.Header().Get(httpapi.RequestIDHeader)
	if len(rid) != 32 {
		t.Fatalf("request id=%q", rid)
	}
	if rid == "client-supplied" {
		t.Fatal("server must not trust client request id")
	}
	var d events.Decision
	if err := json.Unmarshal(rec.Body.Bytes(), &d); err != nil {
		t.Fatalf("decision json: %v", err)
	}
	if d.EventID != "demo_1" || d.Action != "observe" || d.Reason != "test_rule" {
		t.Fatalf("decision=%+v", d)
	}
	if ing.calls != 1 {
		t.Fatalf("ingestor calls=%d", ing.calls)
	}
}

func TestRequestIDsAreUnique(t *testing.T) {
	srv, _ := newReadyServer(t)
	body := []byte(`{"id":"a","kind":"auth","severity":1,"message":"m"}`)
	first := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events", body, nil)
	second := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events", body, nil)
	id1 := first.Header().Get(httpapi.RequestIDHeader)
	id2 := second.Header().Get(httpapi.RequestIDHeader)
	if id1 == "" || id1 == id2 {
		t.Fatalf("ids must be unique, got %q and %q", id1, id2)
	}
}

func TestHealthzAndReadyz(t *testing.T) {
	srv, _ := newReadyServer(t)
	if rec := doRequest(t, srv.Handler(), http.MethodGet, "/healthz", nil, nil); rec.Code != http.StatusOK {
		t.Fatalf("healthz=%d", rec.Code)
	}
	if rec := doRequest(t, srv.Handler(), http.MethodGet, "/readyz", nil, nil); rec.Code != http.StatusOK {
		t.Fatalf("readyz=%d", rec.Code)
	}
}

func TestNotReadyReturns503(t *testing.T) {
	notReady := httpapi.NewServer(&fakeIngestor{}, fakeReadiness{ready: false})
	if rec := doRequest(t, notReady.Handler(), http.MethodGet, "/readyz", nil, nil); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("readyz=%d", rec.Code)
	}
	body := []byte(`{"id":"a","kind":"auth","severity":1,"message":"m"}`)
	rec := doRequest(t, notReady.Handler(), http.MethodPost, "/v1/events", body, nil)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("events while not ready=%d", rec.Code)
	}
}

func TestBadRequestCases(t *testing.T) {
	srv, ing := newReadyServer(t)
	cases := []string{
		``,
		`{broken`,
		`{"id":"a","kind":"auth","severity":1,"message":"m","role":"x"}`,
		`{"id":"a","kind":"auth","severity":1,"message":"m"}{"id":"b","kind":"auth","severity":1,"message":"m"}`,
	}
	for _, raw := range cases {
		rec := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events", []byte(raw), nil)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("body=%q code=%d want 400", raw, rec.Code)
		}
	}
	if ing.calls != 0 {
		t.Fatalf("ingestor must not be called for bad requests, calls=%d", ing.calls)
	}
}

func TestValidationFailureReturns422(t *testing.T) {
	srv, ing := newReadyServer(t)
	raw := `{"id":"a","kind":"auth","severity":11,"message":"m"}`
	rec := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events", []byte(raw), nil)
	if rec.Code != http.StatusUnprocessableEntity {
		t.Fatalf("code=%d", rec.Code)
	}
	if ing.calls != 0 {
		t.Fatalf("ingestor must not be called for invalid event, calls=%d", ing.calls)
	}
}

func TestBodyTooLargeReturns413(t *testing.T) {
	srv, ing := newReadyServer(t)
	big := bytes.Repeat([]byte("a"), int(httpapi.MaxBodyBytes)+1)
	rec := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events", big, nil)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("code=%d", rec.Code)
	}
	if ing.calls != 0 {
		t.Fatal("ingestor must not be called for oversized body")
	}
}

func TestMethodAndPathControl(t *testing.T) {
	srv, _ := newReadyServer(t)
	if rec := doRequest(t, srv.Handler(), http.MethodGet, "/v1/events", nil, nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET /v1/events=%d", rec.Code)
	}
	if rec := doRequest(t, srv.Handler(), http.MethodPut, "/v1/events", []byte(`{}`), nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("PUT /v1/events=%d", rec.Code)
	}
	if rec := doRequest(t, srv.Handler(), http.MethodPost, "/healthz", []byte(`{}`), nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST /healthz=%d", rec.Code)
	}
	if rec := doRequest(t, srv.Handler(), http.MethodGet, "/v1/unknown", nil, nil); rec.Code != http.StatusNotFound {
		t.Fatalf("unknown path=%d", rec.Code)
	}
}

func TestIngestorFailureReturns500(t *testing.T) {
	ing := &fakeIngestor{err: errors.New("processing failed")}
	srv := httpapi.NewServer(ing, fakeReadiness{ready: true})
	raw := `{"id":"a","kind":"auth","severity":1,"message":"m"}`
	rec := doRequest(t, srv.Handler(), http.MethodPost, "/v1/events", []byte(raw), nil)
	if rec.Code != http.StatusInternalServerError {
		t.Fatalf("code=%d", rec.Code)
	}
	if ing.calls != 1 {
		t.Fatalf("calls=%d", ing.calls)
	}
	if strings.Contains(rec.Body.String(), "processing failed") {
		t.Fatal("internal error text must not be exposed")
	}
}
