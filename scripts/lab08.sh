#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/tools/hash_artifact.go ] || { echo "Сначала ЛР7"; exit 1; }
mkdir -p internal/httpapi evidence/lab08

printf '{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}' \
  > testdata/events-single.json

cat > internal/httpapi/decode.go <<'EOF'
package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"example.org/auguard/internal/events"
)

const MaxBodyBytes int64 = 1 << 20

var (
	errBodyTooLarge = errors.New("http body too large")
	errBadJSON     = errors.New("invalid json")
	errTrailing    = errors.New("trailing json value")
	errEmptyBody   = errors.New("empty body")
)

// decodeEvent — строгий парсер одного события.
// Один и тот же путь будет использован позже и в fuzz-тесте.
func decodeEvent(raw []byte, maxBytes int64) (events.Event, error) {
	if int64(len(raw)) > maxBytes {
		return events.Event{}, errBodyTooLarge
	}
	if len(raw) == 0 {
		return events.Event{}, errEmptyBody
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var event events.Event
	if err := dec.Decode(&event); err != nil {
		return events.Event{}, fmt.Errorf("%w: %v", errBadJSON, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return events.Event{}, fmt.Errorf("%w", errTrailing)
	}
	if err := event.Validate(); err != nil {
		var fieldErr *events.ValidationError
		if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
			return events.Event{}, fmt.Errorf("event: %w", err)
		}
	}
	return event, nil
}
EOF

cat > internal/httpapi/server.go <<'EOF'
package httpapi

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"example.org/auguard/internal/events"
)

const (
	MaxHeaderBytes  = 16 << 10
	RequestIDHeader = "X-Au-Guard-Request-Id"
)

type requestIDKey struct{}

// Ingestor принимает одно событие и возвращает решение.
// Сервер не знает про правила, БД и политики.
type Ingestor interface {
	Ingest(context.Context, events.Event) (events.Decision, error)
}

// Readiness позволяет вернуть 503 без падения процесса.
type Readiness interface {
	Ready() bool
}

type Server struct {
	ingestor  Ingestor
	readiness Readiness
}

func NewServer(ingestor Ingestor, readiness Readiness) *Server {
	return &Server{ingestor: ingestor, readiness: readiness}
}

func (s *Server) Handler() http.Handler {
	return withRequestID(http.HandlerFunc(s.route))
}

func (s *Server) route(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/healthz":
		if r.Method != http.MethodGet {
			methodNotAllowed(w, http.MethodGet)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	case "/readyz":
		if r.Method != http.MethodGet {
			methodNotAllowed(w, http.MethodGet)
			return
		}
		if s.readiness == nil || s.readiness.Ready() {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("ready"))
			return
		}
		writeError(w, http.StatusServiceUnavailable, "not ready")
	case "/v1/events":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleEvents(w, r)
	default:
		writeError(w, http.StatusNotFound, "not found")
	}
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	if s.readiness != nil && !s.readiness.Ready() {
		writeError(w, http.StatusServiceUnavailable, "not ready")
		return
	}
	if r.Body == nil {
		writeError(w, http.StatusBadRequest, "empty body")
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, MaxBodyBytes+1))
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	event, err := decodeEvent(body, MaxBodyBytes)
	if err != nil {
		switch {
		case errors.Is(err, errBodyTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, "body too large")
		case errors.Is(err, events.ErrInvalidEvent):
			writeError(w, http.StatusUnprocessableEntity, "invalid event")
		default:
			writeError(w, http.StatusBadRequest, "invalid request body")
		}
		return
	}
	decision, err := s.ingestor.Ingest(r.Context(), event)
	if err != nil {
		if errors.Is(err, events.ErrInvalidEvent) {
			writeError(w, http.StatusUnprocessableEntity, "invalid event")
			return
		}
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeJSON(w, http.StatusOK, decision)
}

func withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newRequestID()
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// newRequestID генерирует собственный идентификатор.
// Клиентский заголовок не читается, поэтому подделать корреляцию нельзя.
func newRequestID() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return hex.EncodeToString(make([]byte, 16))
	}
	return hex.EncodeToString(raw)
}

func methodNotAllowed(w http.ResponseWriter, allowed string) {
	w.Header().Set("Allow", allowed)
	writeError(w, http.StatusMethodNotAllowed, "method not allowed")
}

func writeError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": msg})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
EOF

cat > internal/httpapi/decode_test.go <<'EOF'
package httpapi

import (
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
)

const validEventJSON = `{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}`

func TestDecodeEventValid(t *testing.T) {
	ev, err := decodeEvent([]byte(validEventJSON), MaxBodyBytes)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	if ev.ID != "demo_1" || ev.Kind != "auth" || ev.Severity != 2 {
		t.Fatalf("event=%+v", ev)
	}
}

func TestDecodeEventRejectsUnknownField(t *testing.T) {
	raw := `{"id":"a","kind":"auth","severity":1,"message":"m","role":"admin"}`
	if _, err := decodeEvent([]byte(raw), MaxBodyBytes); err == nil {
		t.Fatal("unknown field must be rejected")
	}
}

func TestDecodeEventRejectsTrailingObject(t *testing.T) {
	raw := validEventJSON + validEventJSON
	if _, err := decodeEvent([]byte(raw), MaxBodyBytes); err == nil {
		t.Fatal("two objects must be rejected")
	}
}

func TestDecodeEventAllowsTrailingWhitespace(t *testing.T) {
	if _, err := decodeEvent([]byte(validEventJSON+"\n"), MaxBodyBytes); err != nil {
		t.Fatalf("trailing newline must be allowed: %v", err)
	}
}

func TestDecodeEventValidationIs422Cause(t *testing.T) {
	raw := `{"id":"a","kind":"auth","severity":11,"message":"m"}`
	_, err := decodeEvent([]byte(raw), MaxBodyBytes)
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("want ErrInvalidEvent, got %v", err)
	}
	var fieldErr *events.ValidationError
	if !errors.As(err, &fieldErr) || fieldErr.Field != "severity" {
		t.Fatalf("want severity field, got %v", err)
	}
}

func TestDecodeEventSizeLimit(t *testing.T) {
	prefix := `{"id":"a","kind":"auth","severity":1,"message":"`
	suffix := `"}`
	base := len(prefix) + len(suffix)

	ok := prefix + strings.Repeat("a", int(MaxBodyBytes)-base) + suffix
	if int64(len(ok)) != MaxBodyBytes {
		t.Fatalf("setup len=%d", len(ok))
	}
	if _, err := decodeEvent([]byte(ok), MaxBodyBytes); err != nil {
		t.Fatalf("1 MiB must pass: %v", err)
	}

	bad := prefix + strings.Repeat("a", int(MaxBodyBytes)-base+1) + suffix
	if _, err := decodeEvent([]byte(bad), MaxBodyBytes); !errors.Is(err, errBodyTooLarge) {
		t.Fatalf("want errBodyTooLarge, got %v", err)
	}
}
EOF

cat > internal/httpapi/server_test.go <<'EOF'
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
EOF

cat > internal/httpapi/live_test.go <<'EOF'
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
EOF

cat > internal/cli/run.go <<'EOF'
package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/pipeline"
)

func Run(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 {
		usage(errOut)
		return 2
	}
	switch args[0] {
	case "ingest":
		return runIngest(ctx, args[1:], in, out, errOut)
	case "serve":
		return runServe(ctx, args[1:], errOut)
	default:
		usage(errOut)
		return 2
	}
}

func usage(errOut io.Writer) {
	fmt.Fprintln(errOut, "usage: au-guard ingest [--input -|FILE] [--workers N] [--queue N] [--max-events N] [--timeout D] [--hash-timeout D]")
	fmt.Fprintln(errOut, "usage: au-guard serve [--addr 127.0.0.1:PORT]")
}

func runIngest(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	cfg := config.Default()
	input := "-"
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch arg {
		case "--input", "--workers", "--queue", "--max-events", "--timeout", "--hash-timeout":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", arg)
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", arg)
			return 2
		}
		i++
		val := args[i]
		switch arg {
		case "--input":
			input = val
		case "--workers":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid workers")
				return 2
			}
			cfg.Workers = n
		case "--queue":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid queue")
				return 2
			}
			cfg.Queue = n
		case "--max-events":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid max-events")
				return 2
			}
			cfg.MaxEvents = n
		case "--timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid timeout")
				return 2
			}
			cfg.Timeout = d
		case "--hash-timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid hash timeout")
				return 2
			}
			cfg.HashTimeout = d
		}
	}
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Timeout)
	defer cancel()

	var source io.Reader = in
	if input != "-" {
		f, err := os.Open(input)
		if err != nil {
			fmt.Fprintln(errOut, "cannot open input")
			return 4
		}
		defer f.Close()
		source = f
	}

	src := pipeline.NewJSONLSource(source, cfg.MaxLineBytes, cfg.MaxEvents)
	enc := json.NewEncoder(out)
	stats, err := pipeline.Process(runCtx, src, pipeline.RuleHandler{},
		cfg.Workers, cfg.Queue,
		func(d events.Decision) error { return enc.Encode(d) })
	fmt.Fprintf(errOut, "read=%d succeeded=%d rejected=%d failed=%d\n",
		stats.Read, stats.Succeeded, stats.Rejected, stats.Failed)
	if err != nil {
		return classify(runCtx, err, errOut, "process")
	}
	return 0
}

type ruleIngestor struct{}

func (ruleIngestor) Ingest(
	ctx context.Context, e events.Event,
) (events.Decision, error) {
	return pipeline.RuleHandler{}.Handle(ctx, e)
}

type readyTrue struct{}

func (readyTrue) Ready() bool { return true }

func runServe(ctx context.Context, args []string, errOut io.Writer) int {
	addr := "127.0.0.1:8080"
	for i := 0; i < len(args); i++ {
		if args[i] != "--addr" {
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintln(errOut, "missing value for --addr")
			return 2
		}
		i++
		addr = args[i]
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" {
		fmt.Fprintln(errOut, "serve addr must be 127.0.0.1:PORT")
		return 2
	}
	cfg := config.Default()
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}

	server := httpapi.NewServer(ruleIngestor{}, readyTrue{})
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           server.Handler(),
		ReadTimeout:       2 * time.Second,
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      5 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    httpapi.MaxHeaderBytes,
		BaseContext: func(_ net.Listener) context.Context {
			return ctx
		},
	}

	errCh := make(chan error, 1)
	go func() {
		errCh <- httpServer.ListenAndServe()
	}()

	select {
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return 0
		}
		fmt.Fprintln(errOut, "serve failed")
		return 4
	case <-ctx.Done():
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		fmt.Fprintln(errOut, "shutdown failed")
		return 4
	}
	return 0
}

func classify(ctx context.Context, err error, errOut io.Writer, stage string) int {
	if errors.Is(err, context.DeadlineExceeded) {
		fmt.Fprintln(errOut, "deadline exceeded")
		return 5
	}
	if errors.Is(err, context.Canceled) {
		fmt.Fprintln(errOut, "canceled")
		return 130
	}
	if ctxErr := ctx.Err(); ctxErr != nil {
		if errors.Is(ctxErr, context.DeadlineExceeded) {
			fmt.Fprintln(errOut, "deadline exceeded")
			return 5
		}
		fmt.Fprintln(errOut, "canceled")
		return 130
	}
	if errors.Is(err, pipeline.ErrInvalidPoolConfig) {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	if errors.Is(err, events.ErrInvalidEvent) ||
		errors.Is(err, pipeline.ErrRejected) ||
		errors.Is(err, pipeline.ErrTrailingJSON) ||
		errors.Is(err, pipeline.ErrLineTooLong) ||
		errors.Is(err, pipeline.ErrEmptyLine) ||
		errors.Is(err, pipeline.ErrMaxEvents) {
		fmt.Fprintf(errOut, "%s: invalid data\n", stage)
		return 3
	}
	var syntaxErr *json.SyntaxError
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &syntaxErr) || errors.As(err, &typeErr) ||
		strings.Contains(err.Error(), "json: unknown field") {
		fmt.Fprintf(errOut, "%s: invalid json\n", stage)
		return 3
	}
	fmt.Fprintf(errOut, "%s: infrastructure error\n", stage)
	return 4
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/cli/run_test.go")
s = p.read_text()
old = 'runCLI(t, "", "serve")'
if old in s:
    s = s.replace(old, 'runCLI(t, "", "frobnicate")', 1)
p.write_text(s)
PY

cat > internal/cli/serve_args_test.go <<'EOF'
package cli_test

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func runServeCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	code := cli.Run(context.Background(), args, strings.NewReader(""), &out, &errOut)
	return code, out.String(), errOut.String()
}

func TestServeRejectsNonLoopback(t *testing.T) {
	for _, addr := range []string{"0.0.0.0:8080", "192.168.1.10:8080", "[::]:8080"} {
		code, out, _ := runServeCLI(t, "serve", "--addr", addr)
		if code != 2 {
			t.Fatalf("addr=%s code=%d want 2", addr, code)
		}
		if out != "" {
			t.Fatalf("stdout must stay clean for addr=%s", addr)
		}
	}
}

func TestServeRejectsMalformedAddr(t *testing.T) {
	code, out, _ := runServeCLI(t, "serve", "--addr", "no-port")
	if code != 2 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestServeRejectsUnknownFlag(t *testing.T) {
	code, out, _ := runServeCLI(t, "serve", "--workers", "4")
	if code != 2 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}
EOF

cat > scripts/lab08-evidence.sh <<'EOF'
#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p evidence/lab08

CGO_ENABLED=0 go test ./internal/httpapi -run TestServerLiveCodes -v \
  > evidence/lab08/http-live.txt 2>&1

if command -v curl >/dev/null 2>&1; then
  PORT=18080
  ./bin/au-guard serve --addr "127.0.0.1:$PORT" \
    >/dev/null 2>evidence/lab08/serve.stderr &
  pid=$!
  trap 'kill $pid 2>/dev/null || true' EXIT

  for _ in $(seq 1 50); do
    if curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done

  code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
  {
    echo "healthz=$(code "http://127.0.0.1:$PORT/healthz")"
    echo "readyz=$(code "http://127.0.0.1:$PORT/readyz")"
    echo "post_valid=$(code -X POST --data-binary @testdata/events-single.json -H 'Content-Type: application/json' "http://127.0.0.1:$PORT/v1/events")"
    echo "post_unknown_field=$(code -X POST --data-binary '{"id":"a","kind":"auth","severity":1,"message":"m","role":"x"}' "http://127.0.0.1:$PORT/v1/events")"
    echo "post_broken_json=$(code -X POST --data-binary '{bad' "http://127.0.0.1:$PORT/v1/events")"
    echo "post_validation=$(code -X POST --data-binary '{"id":"a","kind":"auth","severity":11,"message":"m"}' "http://127.0.0.1:$PORT/v1/events")"
    echo "method_not_allowed=$(code -X PUT --data-binary '{}' "http://127.0.0.1:$PORT/v1/events")"
    echo "not_found=$(code "http://127.0.0.1:$PORT/nope")"
  } > evidence/lab08/http-curl.txt

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
else
  echo "curl unavailable; live-server codes recorded in http-live.txt" \
    > evidence/lab08/http-curl.txt
fi
echo "EVIDENCE OK"
EOF
chmod +x scripts/lab08-evidence.sh

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab08
bash scripts/check.sh > evidence/lab08/check.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./internal/httpapi ./internal/cli \
  > evidence/lab08/race.txt 2>&1
bash scripts/lab08-evidence.sh > evidence/lab08/evidence-run.txt 2>&1
cat evidence/lab08/http-live.txt | tail -n 20

git add -A
git commit -m "lab08: add local HTTP ingestion API"
git tag lab08
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab08
fi
echo "ЛР8 готова: тег lab08"