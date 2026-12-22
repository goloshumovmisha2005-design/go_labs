package httpapi_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"example.org/auguard/internal/httpapi"
)

const secretMarker = "PRIVATE_TEST_MARKER"

func totalRows(t *testing.T, st interface {
	CountRows(context.Context, string) (int, error)
}) int {
	t.Helper()
	total := 0
	for _, table := range []string{"events", "decisions", "approvals", "review_actions", "idempotency_keys"} {
		n, err := st.CountRows(context.Background(), table)
		if err != nil {
			t.Fatal(err)
		}
		total += n
	}
	return total
}

// TestRejectsSecondJSONValue закрепляет дефект ЛР8: первый Decode
// не доказывает, что в теле ровно одно значение.
func TestRejectsSecondJSONValue(t *testing.T) {
	h, st, ing := newTestServerWithIngestor(t)
	one := `{"id":"evt-a","kind":"auth","severity":1,"message":"m"}`
	cases := []struct {
		name string
		body string
		want int
	}{
		{"two_objects", one + one, http.StatusBadRequest},
		{"object_then_scalar", one + ` 7`, http.StatusBadRequest},
		{"unknown_field", `{"id":"a","kind":"auth","severity":1,"message":"m","role":"administrator"}`, http.StatusBadRequest},
		{"broken_json", `{broken`, http.StatusBadRequest},
		{"severity_out_of_range", `{"id":"a","kind":"auth","severity":11,"message":"m"}`, http.StatusUnprocessableEntity},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			before := totalRows(t, st)
			rec := doReq(t, h, "POST", "/v1/events", "operator-token", []byte(tc.body))
			if rec.Code != tc.want {
				t.Fatalf("code=%d want %d body=%s", rec.Code, tc.want, rec.Body.String())
			}
			if calls, _ := ing.snapshot(); calls != 0 {
				t.Fatalf("ingestor called %d times on rejected input", calls)
			}
			if after := totalRows(t, st); after != before {
				t.Fatalf("store changed: before=%d after=%d", before, after)
			}
		})
	}
}

func TestOversizedBodyReturns413WithoutEffect(t *testing.T) {
	h, st, ing := newTestServerWithIngestor(t)
	big := bytes.Repeat([]byte("a"), int(httpapi.MaxBodyBytes)+1)
	before := totalRows(t, st)
	rec := doReq(t, h, "POST", "/v1/events", "operator-token", big)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("code=%d", rec.Code)
	}
	if calls, _ := ing.snapshot(); calls != 0 {
		t.Fatalf("calls=%d", calls)
	}
	if after := totalRows(t, st); after != before {
		t.Fatalf("store changed: %d -> %d", before, after)
	}
}

// TestBodyCannotEscalateRole: роль приходит только из TokenRecord.
func TestBodyCannotEscalateRole(t *testing.T) {
	h, st, ing := newTestServerWithIngestor(t)
	body := []byte(`{"id":"evt-x","kind":"auth","severity":1,"message":"m","role":"administrator","actor_id":"admin-1"}`)
	rec := doReq(t, h, "POST", "/v1/events", "reader-token", body)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("code=%d body=%s", rec.Code, rec.Body.String())
	}
	if calls, _ := ing.snapshot(); calls != 0 {
		t.Fatalf("calls=%d", calls)
	}
	if n := totalRows(t, st); n != 0 {
		t.Fatalf("rows=%d", n)
	}
}

func TestReaderCannotIngestOrHash(t *testing.T) {
	h, st, ing := newTestServerWithIngestor(t)
	event := []byte(`{"id":"evt-r","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "reader-token", event); rec.Code != http.StatusForbidden {
		t.Fatalf("ingest=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/tools/hash_artifact", "reader-token", []byte(`{"path":"alpha.txt"}`)); rec.Code != http.StatusForbidden {
		t.Fatalf("hash=%d", rec.Code)
	}
	if calls, _ := ing.snapshot(); calls != 0 {
		t.Fatalf("calls=%d", calls)
	}
	if n := totalRows(t, st); n != 0 {
		t.Fatalf("rows=%d", n)
	}
	entries, err := st.AuditEntries(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("denial audit entries=%d", len(entries))
	}
	for _, e := range entries {
		if e.Outcome != "deny" || e.ActorID != "reader-1" {
			t.Fatalf("entry=%+v", e)
		}
	}
}

func TestReaderCanReadArtifact(t *testing.T) {
	h, _, _ := newTestServerWithIngestor(t)
	rec := doReq(t, h, "POST", "/v1/tools/read_artifact", "reader-token", []byte(`{"path":"alpha.txt"}`))
	if rec.Code != http.StatusOK {
		t.Fatalf("read=%d body=%s", rec.Code, rec.Body.String())
	}
}

// TestApprovalCannotChangeArguments: подтверждение привязано к точным
// аргументам, изменение одного поля не проходит и не создаёт эффект.
func TestApprovalCannotChangeArguments(t *testing.T) {
	h, st, _ := newTestServerWithIngestor(t)
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token",
		[]byte(`{"id":"evt-007","kind":"auth","severity":2,"message":"m"}`)); rec.Code != 200 {
		t.Fatalf("seed event=%d", rec.Code)
	}
	create := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", create)
	if rec.Code != 201 {
		t.Fatalf("create=%d", rec.Code)
	}
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`)); rec.Code != 200 {
		t.Fatalf("confirm=%d", rec.Code)
	}

	cases := []struct {
		name string
		body string
		want int
	}{
		{"changed_resolution", `{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"false_positive"}}`, http.StatusForbidden},
		{"changed_event", `{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-404","resolution_code":"investigated"}}`, http.StatusForbidden},
		{"unknown_approval", `{"approval_id":"does-not-exist","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`, http.StatusNotFound},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", []byte(tc.body))
			if rec.Code != tc.want {
				t.Fatalf("code=%d want %d body=%s", rec.Code, tc.want, rec.Body.String())
			}
			n, err := st.CountRows(context.Background(), "review_actions")
			if err != nil || n != 0 {
				t.Fatalf("review_actions=%d err=%v", n, err)
			}
		})
	}

	good := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", good); rec.Code != 200 {
		t.Fatalf("exact args must pass: %d %s", rec.Code, rec.Body.String())
	}
	n, _ := st.CountRows(context.Background(), "review_actions")
	if n != 1 {
		t.Fatalf("review_actions=%d", n)
	}
}

func TestOtherActorCannotUseApproval(t *testing.T) {
	h, st, _ := newTestServerWithIngestor(t)
	doReq(t, h, "POST", "/v1/events", "operator-token",
		[]byte(`{"id":"evt-007","kind":"auth","severity":2,"message":"m"}`))
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token",
		[]byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`))
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`))

	body := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "admin-token", body); rec.Code != http.StatusForbidden {
		t.Fatalf("admin executing operator approval=%d", rec.Code)
	}
	n, _ := st.CountRows(context.Background(), "review_actions")
	if n != 0 {
		t.Fatalf("effect happened: %d", n)
	}
}

func TestConfirmRequiresDifferentAdministrator(t *testing.T) {
	h, st, _ := newTestServerWithIngestor(t)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token",
		[]byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`))
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	path := "/v1/approvals/" + created.ID + "/confirm"

	if rec := doReq(t, h, "POST", path, "operator-token", []byte(`{}`)); rec.Code != http.StatusForbidden {
		t.Fatalf("operator confirm=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", path, "reader-token", []byte(`{}`)); rec.Code != http.StatusForbidden {
		t.Fatalf("reader confirm=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", path, "admin-token", []byte(`{}`)); rec.Code != http.StatusOK {
		t.Fatalf("admin confirm=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", path, "admin-token", []byte(`{}`)); rec.Code != http.StatusConflict {
		t.Fatalf("repeat confirm=%d", rec.Code)
	}
	n, _ := st.CountRows(context.Background(), "review_actions")
	if n != 0 {
		t.Fatal("confirm must not execute the tool")
	}
}

// TestAuditHasNoSecrets: журнал отказа не содержит message и Authorization.
func TestAuditHasNoSecrets(t *testing.T) {
	h, st, _ := newTestServerWithIngestor(t)
	body := []byte(`{"id":"evt-s","kind":"auth","severity":2,"message":"` + secretMarker + `"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "reader-token", body); rec.Code != http.StatusForbidden {
		t.Fatalf("code=%d", rec.Code)
	}
	entries, err := st.AuditEntries(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) == 0 {
		t.Fatal("denial must be audited")
	}
	for _, e := range entries {
		blob := e.RequestID + e.ActorID + e.Action + e.TargetID + e.Outcome + e.DetailsHash
		if strings.Contains(blob, secretMarker) {
			t.Fatal("audit leaked event message")
		}
		if strings.Contains(blob, "reader-token") || strings.Contains(strings.ToLower(blob), "bearer") {
			t.Fatal("audit leaked credential")
		}
	}
}

func TestRequestIDIsServerGenerated(t *testing.T) {
	h, _, _ := newTestServerWithIngestor(t)
	req := httptest.NewRequest("POST", "/v1/events",
		strings.NewReader(`{"id":"evt-id","kind":"auth","severity":1,"message":"m"}`))
	req.Header.Set("Authorization", "Bearer operator-token")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set(httpapi.RequestIDHeader, "client-supplied")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)

	resp := rec.Result()
	defer resp.Body.Close()
	got := resp.Header.Get(httpapi.RequestIDHeader)
	if len(got) != 32 {
		t.Fatalf("request id=%q", got)
	}
	if got == "client-supplied" {
		t.Fatal("server trusted client request id")
	}
	if resp.Header.Get("Content-Type") != "application/json" {
		t.Fatalf("content type=%q", resp.Header.Get("Content-Type"))
	}
}

func TestUnknownRouteAndMethod(t *testing.T) {
	h, _, ing := newTestServerWithIngestor(t)
	if rec := doReq(t, h, "GET", "/nope", "operator-token", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("unknown route=%d", rec.Code)
	}
	if rec := doReq(t, h, "GET", "/v1/events", "operator-token", nil); rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("wrong method=%d", rec.Code)
	}
	if calls, _ := ing.snapshot(); calls != 0 {
		t.Fatalf("calls=%d", calls)
	}
}
