package httpapi_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/tools"
)

type fakeIngestor struct {
	calls int
	err   error
}

func (f *fakeIngestor) Ingest(_ context.Context, e events.Event) (events.Decision, error) {
	f.calls++
	if f.err != nil {
		return events.Decision{}, f.err
	}
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "test_rule"}, nil
}

type fakeReadiness struct{ ready bool }

func (f fakeReadiness) Ready() bool { return f.ready }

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

func newTestServer(t *testing.T, ing *fakeIngestor, deps httpapi.Deps) http.Handler {
	t.Helper()
	if deps.Records == nil {
		deps.Records = testRecords()
	}
	return httpapi.NewServer(ing, fakeReadiness{ready: true}, deps).Handler()
}

func TestPublicHealthAndReady(t *testing.T) {
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{})
	if rec := doReq(t, h, "GET", "/healthz", "", nil); rec.Code != 200 {
		t.Fatalf("healthz=%d", rec.Code)
	}
	if rec := doReq(t, h, "GET", "/readyz", "", nil); rec.Code != 200 {
		t.Fatalf("readyz=%d", rec.Code)
	}
}

func TestEventsRequiresAuthAndRole(t *testing.T) {
	ing := &fakeIngestor{}
	h := newTestServer(t, ing, httpapi.Deps{})
	body := []byte(`{"id":"evt-1","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "", body); rec.Code != 401 {
		t.Fatalf("no auth=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/events", "reader-token", body); rec.Code != 403 {
		t.Fatalf("reader=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 200 {
		t.Fatalf("operator=%d body=%s", rec.Code, rec.Body.String())
	}
	if ing.calls != 1 {
		t.Fatalf("calls=%d", ing.calls)
	}
}

func TestEventsStrictJSONStillApplies(t *testing.T) {
	ing := &fakeIngestor{}
	h := newTestServer(t, ing, httpapi.Deps{})
	cases := []struct {
		body string
		want int
	}{
		{`{"id":"a","kind":"auth","severity":1,"message":"m","role":"administrator"}`, 400},
		{`{"id":"a","kind":"auth","severity":11,"message":"m"}`, 422},
		{`{broken`, 400},
	}
	for _, tc := range cases {
		rec := doReq(t, h, "POST", "/v1/events", "operator-token", []byte(tc.body))
		if rec.Code != tc.want {
			t.Fatalf("body=%s code=%d want %d", tc.body, rec.Code, tc.want)
		}
	}
	if ing.calls != 0 {
		t.Fatalf("ingestor called %d times on bad input", ing.calls)
	}
}

func artifactFixture(t *testing.T) *tools.ArtifactReader {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "alpha.txt"), []byte("lab06 fixture alpha\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r, err := tools.NewArtifactReader(dir, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close() })
	return r
}

func TestReadArtifactAllowedForReader(t *testing.T) {
	artifacts := artifactFixture(t)
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Artifacts: artifacts})
	rec := doReq(t, h, "POST", "/v1/tools/read_artifact", "reader-token", []byte(`{"path":"alpha.txt"}`))
	if rec.Code != 200 {
		t.Fatalf("read=%d body=%s", rec.Code, rec.Body.String())
	}
}

func TestHashArtifactDeniedForReader(t *testing.T) {
	artifacts := artifactFixture(t)
	hasher, err := tools.NewHashArtifact(artifacts, tools.MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Artifacts: artifacts, Hasher: hasher})
	rec := doReq(t, h, "POST", "/v1/tools/hash_artifact", "reader-token", []byte(`{"path":"alpha.txt"}`))
	if rec.Code != 403 {
		t.Fatalf("hash reader=%d", rec.Code)
	}
}

func TestApprovalFullCycleAndRepeat(t *testing.T) {
	approvals := authn.NewApprovalStore()
	reviews := &tools.ReviewLog{}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Approvals: approvals, Reviews: reviews})

	createBody := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", createBody)
	if rec.Code != 201 {
		t.Fatalf("create=%d body=%s", rec.Code, rec.Body.String())
	}
	var created struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatal(err)
	}

	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "operator-token", []byte(`{}`)); rec.Code != 403 {
		t.Fatalf("operator confirm=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`)); rec.Code != 200 {
		t.Fatalf("admin confirm=%d body=%s", rec.Code, rec.Body.String())
	}

	execBody := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", execBody); rec.Code != 200 {
		t.Fatalf("execute=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", execBody); rec.Code != 409 {
		t.Fatalf("repeat=%d", rec.Code)
	}
	if len(reviews.Snapshot()) != 1 {
		t.Fatalf("reviews=%d", len(reviews.Snapshot()))
	}
}

func TestApprovalChangedArgumentsRejected(t *testing.T) {
	approvals := authn.NewApprovalStore()
	reviews := &tools.ReviewLog{}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Approvals: approvals, Reviews: reviews})
	createBody := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", createBody)
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`))

	changed := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"false_positive"}}`)
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", changed); rec.Code != 403 {
		t.Fatalf("changed args=%d", rec.Code)
	}
	if len(reviews.Snapshot()) != 0 {
		t.Fatal("changed args must not create review effect")
	}
}

func TestApprovalConcurrentUseOnlyOneSucceeds(t *testing.T) {
	approvals := authn.NewApprovalStore()
	reviews := &tools.ReviewLog{}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Approvals: approvals, Reviews: reviews})
	createBody := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", createBody)
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`))
	execBody := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)

	var wg sync.WaitGroup
	codes := make(chan int, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", execBody)
			codes <- rec.Code
		}()
	}
	wg.Wait()
	close(codes)
	ok, conflict := 0, 0
	for c := range codes {
		switch c {
		case 200:
			ok++
		case 409:
			conflict++
		default:
			t.Fatalf("unexpected code %d", c)
		}
	}
	if ok != 1 || conflict != 1 {
		t.Fatalf("ok=%d conflict=%d", ok, conflict)
	}
	if len(reviews.Snapshot()) != 1 {
		t.Fatalf("reviews=%d", len(reviews.Snapshot()))
	}
}

func TestIngestorFailureReturns500(t *testing.T) {
	ing := &fakeIngestor{err: errors.New("boom")}
	h := newTestServer(t, ing, httpapi.Deps{})
	body := []byte(`{"id":"a","kind":"auth","severity":1,"message":"m"}`)
	rec := doReq(t, h, "POST", "/v1/events", "operator-token", body)
	if rec.Code != 500 {
		t.Fatalf("code=%d", rec.Code)
	}
}
