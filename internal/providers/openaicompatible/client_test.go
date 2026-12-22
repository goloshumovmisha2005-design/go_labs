package openaicompatible_test

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.org/auguard/internal/providers"
	"example.org/auguard/internal/providers/openaicompatible"
)

const finalBody = `{"choices":[{"message":{"role":"assistant","content":"Готово"},"finish_reason":"stop"}]}`

func newTestClient(t *testing.T, ts *httptest.Server) *openaicompatible.Client {
	t.Helper()
	cfg := openaicompatible.Config{
		Endpoint:  ts.URL,
		Model:     "test-model",
		APIKey:    "SECRET-TEST-KEY",
		Transport: ts.Client().Transport,
		Timeout:   5 * time.Second,
		Backoff:   time.Millisecond,
	}
	c, err := openaicompatible.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func simpleRequest() providers.Request {
	return providers.Request{Messages: []providers.Message{{Role: "user", Content: "hi"}}}
}

func TestClientFinalResponse(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	resp, err := c.Complete(context.Background(), simpleRequest())
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "final" || resp.Text != "Готово" {
		t.Fatalf("resp=%+v", resp)
	}
}

func TestClientSendsAuthorizationHeaderNotURL(t *testing.T) {
	var gotAuth string
	var gotURL string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		gotURL = r.URL.String()
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err != nil {
		t.Fatal(err)
	}
	if gotAuth != "Bearer SECRET-TEST-KEY" {
		t.Fatalf("auth header=%q", gotAuth)
	}
	if strings.Contains(gotURL, "SECRET-TEST-KEY") {
		t.Fatal("api key leaked into URL")
	}
}

func TestClientRetriesOn503ThenSucceeds(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := atomic.AddInt32(&calls, 1)
		if n == 1 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	resp, err := c.Complete(context.Background(), simpleRequest())
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "final" {
		t.Fatalf("resp=%+v", resp)
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("calls=%d want 2", got)
	}
}

func TestClientMaxTwoAttemptsOnPersistent503(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("calls=%d want 2", got)
	}
}

func TestClientNoRetryOn400(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.WriteHeader(http.StatusBadRequest)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("calls=%d want 1", got)
	}
}

func TestClientNoRetryOn401(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("calls=%d want 1", got)
	}
}

func TestClientMalformedBodySingleAttempt(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.Write([]byte(`{broken`))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("calls=%d want 1", got)
	}
}

func TestClientBodyTooLarge(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(finalBody + strings.Repeat("a", 1<<20)))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error for oversized body")
	}
}

func TestClientTimeout(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(300 * time.Millisecond)
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := c.Complete(ctx, simpleRequest()); err == nil {
		t.Fatal("want timeout error")
	}
}

func TestClientNoRedirect(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/elsewhere", http.StatusFound)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("redirect must be rejected")
	}
}

func TestClientDoesNotLeakKeyInError(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	_, err := c.Complete(context.Background(), simpleRequest())
	if err == nil {
		t.Fatal("want error")
	}
	if strings.Contains(err.Error(), "SECRET-TEST-KEY") {
		t.Fatal("error leaked api key")
	}
}

func TestNewClientRejectsHTTPInProduction(t *testing.T) {
	_, err := openaicompatible.NewClient(openaicompatible.Config{
		Endpoint: "http://api.example.com/v1",
	})
	if err == nil {
		t.Fatal("http endpoint must be rejected in production mode")
	}
}

func TestNewClientRejectsUnknownHost(t *testing.T) {
	_, err := openaicompatible.NewClient(openaicompatible.Config{
		Endpoint:   "https://evil.example.com/v1",
		AllowHosts: []string{"api.trusted.example"},
	})
	if err == nil {
		t.Fatal("unknown host must be rejected")
	}
}
