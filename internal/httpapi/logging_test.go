package httpapi_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/observe"
	"example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func newLoggedServer(t *testing.T, sink *syncBuffer) http.Handler {
	t.Helper()
	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "alpha.txt"), []byte("lab06 fixture alpha\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	artifacts, err := tools.NewArtifactReader(dir, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = artifacts.Close() })
	hasher, err := tools.NewHashArtifact(artifacts, tools.MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	return httpapi.NewServer(&fakeIngestor{}, st, httpapi.Deps{
		Logger:    observe.NewLogger(sink),
		Records:   testRecords(),
		Artifacts: artifacts,
		Hasher:    hasher,
		Store:     st,
	}).Handler()
}

// TestLogHasCorrelationAndNoSecrets: журнал содержит ID и outcome,
// но не message, токен и заголовок Authorization.
func TestLogHasCorrelationAndNoSecrets(t *testing.T) {
	sink := &syncBuffer{}
	h := newLoggedServer(t, sink)

	body := []byte(`{"id":"evt-log","kind":"auth","severity":2,"message":"` + secretMarker + `"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 200 {
		t.Fatalf("accepted=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec := doReq(t, h, "POST", "/v1/events", "reader-token", body); rec.Code != 403 {
		t.Fatalf("denied=%d", rec.Code)
	}

	logs := sink.String()
	if logs == "" {
		t.Fatal("logger produced no output")
	}
	if strings.Contains(logs, secretMarker) {
		t.Fatal("log leaked event message")
	}
	if strings.Contains(logs, "operator-token") || strings.Contains(logs, "reader-token") {
		t.Fatal("log leaked credential")
	}
	if strings.Contains(strings.ToLower(logs), "authorization") {
		t.Fatal("log leaked authorization header")
	}

	var sawRunID, sawDenied, sawAllowed bool
	for _, line := range strings.Split(strings.TrimSpace(logs), "\n") {
		var rec map[string]any
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			t.Fatalf("log line is not JSON: %v", err)
		}
		if rec["request_id"] == nil || rec["request_id"] == "" {
			t.Fatalf("missing request_id: %s", line)
		}
		switch rec["outcome"] {
		case "allowed":
			sawAllowed = true
			if rec["run_id"] != nil && rec["run_id"] != "" {
				sawRunID = true
			}
		case "denied":
			sawDenied = true
			if rec["error_category"] != observe.CategoryDenied {
				t.Fatalf("denied category=%v", rec["error_category"])
			}
		}
	}
	if !sawAllowed || !sawDenied || !sawRunID {
		t.Fatalf("missing correlation: allowed=%v denied=%v run_id=%v", sawAllowed, sawDenied, sawRunID)
	}
}

func TestRequestIDsAreUniquePerRequest(t *testing.T) {
	sink := &syncBuffer{}
	h := newLoggedServer(t, sink)
	body := []byte(`{"id":"evt-uniq","kind":"auth","severity":1,"message":"m"}`)
	seen := map[string]bool{}
	for i := 0; i < 3; i++ {
		rec := doReq(t, h, "POST", "/v1/events", "operator-token", body)
		id := rec.Header().Get(httpapi.RequestIDHeader)
		if id == "" || seen[id] {
			t.Fatalf("duplicate or empty request id: %q", id)
		}
		seen[id] = true
	}
}

// TestPprofNotOnAPIRouter: диагностические обработчики не зарегистрированы на API.
func TestPprofNotOnAPIRouter(t *testing.T) {
	sink := &syncBuffer{}
	h := newLoggedServer(t, sink)
	for _, path := range []string{"/debug/pprof/", "/debug/pprof/heap", "/debug/pprof/cmdline"} {
		if rec := doReq(t, h, "GET", path, "operator-token", nil); rec.Code != http.StatusNotFound {
			t.Fatalf("%s on API=%d want 404", path, rec.Code)
		}
	}
}
