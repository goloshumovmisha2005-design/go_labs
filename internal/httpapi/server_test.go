package httpapi_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

type fakeIngestor struct{ calls int }

func (f *fakeIngestor) Ingest(_ context.Context, e events.Event) (events.Decision, error) {
	f.calls++
	action, reason := "observe", "low_severity"
	if e.Severity >= 7 {
		action, reason = "review", "high_severity"
	}
	return events.Decision{EventID: e.ID, Action: action, Reason: reason}, nil
}

func testRecord(actor string, role authn.Role, token string) authn.TokenRecord {
	return authn.TokenRecord{ActorID: actor, Role: role, SHA256: sha256.Sum256([]byte(token))}
}

func testRecords() []authn.TokenRecord {
	return []authn.TokenRecord{
		testRecord("reader-1", authn.Reader, "reader-token"),
		testRecord("operator-1", authn.Operator, "operator-token"),
		testRecord("admin-1", authn.Administrator, "admin-token"),
	}
}

func doReq(t *testing.T, h http.Handler, method, path, token string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, bytes.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func newTestServer(t *testing.T) (http.Handler, *store.Store) {
	t.Helper()
	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "alpha.txt"), []byte("lab06 fixture alpha\n"), 0o600)
	artifacts, err := tools.NewArtifactReader(dir, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = artifacts.Close() })
	hasher, err := tools.NewHashArtifact(artifacts, tools.MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	ing := &fakeIngestor{}
	h := httpapi.NewServer(ing, st, httpapi.Deps{
		Records:   testRecords(),
		Artifacts: artifacts,
		Hasher:    hasher,
		Store:     st,
	}).Handler()
	return h, st
}

func TestEventsStoredAndDuplicateConflict(t *testing.T) {
	h, _ := newTestServer(t)
	body := []byte(`{"id":"evt-1","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 200 {
		t.Fatalf("first=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 409 {
		t.Fatalf("duplicate=%d", rec.Code)
	}
}

func TestApprovalCycleWithStore(t *testing.T) {
	h, _ := newTestServer(t)
	event := []byte(`{"id":"evt-007","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", event); rec.Code != 200 {
		t.Fatalf("event=%d", rec.Code)
	}
	create := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", create)
	if rec.Code != 201 {
		t.Fatalf("create=%d body=%s", rec.Code, rec.Body.String())
	}
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)

	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`)); rec.Code != 200 {
		t.Fatalf("confirm=%d body=%s", rec.Code, rec.Body.String())
	}
	exec := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	req := httptest.NewRequest("POST", "/v1/tools/mark_reviewed", bytes.NewReader(exec))
	req.Header.Set("Authorization", "Bearer operator-token")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", "key-1")
	rec2 := httptest.NewRecorder()
	h.ServeHTTP(rec2, req)
	if rec2.Code != 200 {
		t.Fatalf("execute=%d body=%s", rec2.Code, rec2.Body.String())
	}

	req2 := httptest.NewRequest("POST", "/v1/tools/mark_reviewed", bytes.NewReader(exec))
	req2.Header.Set("Authorization", "Bearer operator-token")
	req2.Header.Set("Content-Type", "application/json")
	req2.Header.Set("Idempotency-Key", "key-1")
	rec3 := httptest.NewRecorder()
	h.ServeHTTP(rec3, req2)
	if rec3.Code != 200 || rec3.Header().Get("Idempotency-Replayed") != "true" {
		t.Fatalf("replay=%d headers=%v", rec3.Code, rec3.Header())
	}
}
