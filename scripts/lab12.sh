#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/store/store.go ] || { echo "Сначала ЛР10–11"; exit 1; }
mkdir -p internal/observe evidence/lab12 docs

cat > internal/observe/log.go <<'EOF'
package observe

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"io"
	"log/slog"
)

// Стабильные категории ошибок: в журнал не попадает текст ошибки драйвера,
// тело запроса, токен или заголовок Authorization.
const (
	CategoryBadJSON       = "bad_json"
	CategoryDenied        = "denied"
	CategoryDBUnavailable = "db_unavailable"
	CategoryTimeout       = "timeout"
	CategoryInternal      = "internal"
	CategoryNotFound      = "not_found"
	CategoryMethod        = "method_not_allowed"
	CategoryConflict      = "conflict"
	CategoryExpired       = "expired"
	CategoryTooLarge      = "too_large"
	CategoryInvalidEvent  = "invalid_event"
)

func NewLogger(w io.Writer) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, &slog.HandlerOptions{Level: slog.LevelInfo}))
}

func NewID() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return hex.EncodeToString(make([]byte, 16))
	}
	return hex.EncodeToString(raw)
}

type runKey struct{}

func WithRunID(ctx context.Context, id string) context.Context {
	return context.WithValue(ctx, runKey{}, id)
}

func RunID(ctx context.Context) string {
	id, _ := ctx.Value(runKey{}).(string)
	return id
}
EOF

cat > internal/observe/debug.go <<'EOF'
package observe

import (
	"errors"
	"net"
	"net/http"
	"net/http/pprof"
)

// DebugAddr — единственный разрешённый адрес диагностики.
const DebugAddr = "127.0.0.1:6060"

// Импорт net/http/pprof регистрирует обработчики на DefaultServeMux через init;
// сбрасываем его, чтобы диагностика существовала только на приватном mux.
func init() { http.DefaultServeMux = http.NewServeMux() }

var ErrDebugAddr = errors.New("debug addr must be 127.0.0.1:6060 or empty")

func ValidateDebugAddr(addr string) error {
	if addr == "" {
		return nil
	}
	if addr != DebugAddr {
		return ErrDebugAddr
	}
	host, port, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" || port != "6060" {
		return ErrDebugAddr
	}
	return nil
}

// DebugHandler возвращает приватный mux. Обработчики pprof не регистрируются
// ни на http.DefaultServeMux, ни на маршрутизаторе API.
func DebugHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/debug/pprof/", pprof.Index)
	mux.HandleFunc("/debug/pprof/cmdline", pprof.Cmdline)
	mux.HandleFunc("/debug/pprof/profile", pprof.Profile)
	mux.HandleFunc("/debug/pprof/symbol", pprof.Symbol)
	mux.HandleFunc("/debug/pprof/trace", pprof.Trace)
	return mux
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/httpapi/server.go")
s = p.read_text()

# 1. imports
old = '\t"example.org/auguard/internal/authn"\n'
assert s.count(old) == 1
s = s.replace(old, old + '\t"example.org/auguard/internal/observe"\n', 1)
old = '\t"net/http"\n'
assert s.count(old) == 1
s = s.replace(old, old + '\t"log/slog"\n', 1)

# 2. Deps.Logger
old = '''type Deps struct {
	Records   []authn.TokenRecord'''
assert s.count(old) == 1
s = s.replace(old, '''type Deps struct {
	Logger    *slog.Logger
	Records   []authn.TokenRecord''', 1)

# 3. Server.logger
old = '''type Server struct {
	ingestor  Ingestor
	readiness Readiness
	deps      Deps
}'''
assert s.count(old) == 1
s = s.replace(old, '''type Server struct {
	ingestor  Ingestor
	readiness Readiness
	deps      Deps
	logger    *slog.Logger
}

type correlation struct {
	RequestID string
	RunID     string
	ActorID   string
	Role      string
}

type correlationKey struct{}

func correlationFrom(ctx context.Context) *correlation {
	c, _ := ctx.Value(correlationKey{}).(*correlation)
	return c
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(p []byte) (int, error) {
	if r.status == 0 {
		r.status = http.StatusOK
	}
	return r.ResponseWriter.Write(p)
}''', 1)

# 4. NewServer logger default
old = '''func NewServer(ingestor Ingestor, readiness Readiness, deps Deps) *Server {
	return &Server{ingestor: ingestor, readiness: readiness, deps: deps}
}'''
assert s.count(old) == 1
s = s.replace(old, '''func NewServer(ingestor Ingestor, readiness Readiness, deps Deps) *Server {
	logger := deps.Logger
	if logger == nil {
		logger = observe.NewLogger(io.Discard)
	}
	return &Server{ingestor: ingestor, readiness: readiness, deps: deps, logger: logger}
}''', 1)

# 5. Handler uses method middleware
old = 'return withRequestID(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {'
assert s.count(old) == 1
s = s.replace(old, 'return s.withRequestID(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {', 1)

# 6. middleware with logging
old = '''func withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newID()
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}'''
assert s.count(old) == 1
s = s.replace(old, '''func (s *Server) withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newID()
		corr := &correlation{RequestID: id}
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		ctx = context.WithValue(ctx, correlationKey{}, corr)
		rec := &statusRecorder{ResponseWriter: w}
		start := time.Now()
		next.ServeHTTP(rec, r.WithContext(ctx))
		if rec.status == 0 {
			rec.status = http.StatusOK
		}
		s.logRequest(r, corr, rec.status, time.Since(start))
	})
}

func outcomeFor(status int) (string, string) {
	switch {
	case status >= 200 && status < 300:
		return "allowed", ""
	case status == http.StatusUnauthorized, status == http.StatusForbidden:
		return "denied", observe.CategoryDenied
	case status == http.StatusBadRequest:
		return "rejected", observe.CategoryBadJSON
	case status == http.StatusUnprocessableEntity:
		return "rejected", observe.CategoryInvalidEvent
	case status == http.StatusRequestEntityTooLarge:
		return "rejected", observe.CategoryTooLarge
	case status == http.StatusNotFound:
		return "rejected", observe.CategoryNotFound
	case status == http.StatusMethodNotAllowed:
		return "rejected", observe.CategoryMethod
	case status == http.StatusConflict:
		return "rejected", observe.CategoryConflict
	case status == http.StatusGone:
		return "rejected", observe.CategoryExpired
	case status == http.StatusServiceUnavailable:
		return "unavailable", observe.CategoryDBUnavailable
	default:
		return "error", observe.CategoryInternal
	}
}

// logRequest пишет только безопасные поля корреляции.
func (s *Server) logRequest(r *http.Request, corr *correlation, status int, d time.Duration) {
	outcome, category := outcomeFor(status)
	attrs := []any{
		"request_id", corr.RequestID,
		"route", r.URL.Path,
		"method", r.Method,
		"status", status,
		"outcome", outcome,
		"duration_ms", d.Milliseconds(),
	}
	if corr.RunID != "" {
		attrs = append(attrs, "run_id", corr.RunID)
	}
	if corr.ActorID != "" {
		attrs = append(attrs, "actor_id", corr.ActorID, "role", corr.Role)
	}
	if category != "" {
		attrs = append(attrs, "error_category", category)
	}
	s.logger.Info("http_request", attrs...)
}''', 1)

# 7. protectedRoute records principal
old = '''	p, ok := authn.FromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthenticated")
		return
	}
	path := r.URL.Path'''
assert s.count(old) == 1
s = s.replace(old, '''	p, ok := authn.FromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthenticated")
		return
	}
	if corr := correlationFrom(r.Context()); corr != nil {
		corr.ActorID = p.ActorID
		corr.Role = string(p.Role)
	}
	path := r.URL.Path''', 1)

# 8. run_id per accepted event pipeline
old = '''	decision, err := s.ingestor.Ingest(r.Context(), event)'''
assert s.count(old) == 1
s = s.replace(old, '''	runID := observe.NewID()
	if corr := correlationFrom(r.Context()); corr != nil {
		corr.RunID = runID
	}
	ctx := observe.WithRunID(r.Context(), runID)
	decision, err := s.ingestor.Ingest(ctx, event)''', 1)

old = '''	if err := s.deps.Store.RecordEvent(r.Context(), requestID, p.ActorID, event, decision); err != nil {'''
assert s.count(old) == 1
s = s.replace(old, '''	if err := s.deps.Store.RecordEvent(ctx, requestID, p.ActorID, event, decision); err != nil {''', 1)

p.write_text(s)
print("server.go patched")
PY

cat > internal/httpapi/json_fuzz_test.go <<'EOF'
package httpapi

import (
	"bytes"
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
)

func oversizedSeed() []byte {
	prefix := `{"id":"a","kind":"auth","severity":1,"message":"`
	suffix := `"}`
	pad := int(MaxBodyBytes) + 1 - len(prefix) - len(suffix)
	return []byte(prefix + strings.Repeat("a", pad) + suffix)
}

// FuzzEventDecode исследует тот же строгий декодер, что и HTTP-обработчик.
func FuzzEventDecode(f *testing.F) {
	f.Add([]byte(`{"id":"evt-1","kind":"auth","severity":1,"message":"ok"}`))
	f.Add([]byte(``))
	f.Add([]byte(`{"id":"a","kind":"auth","severity":1,"message":"m","role":"administrator"}`))
	f.Add([]byte(`{"id":"a","kind":"auth","severity":1,"message":"m"}{"id":"b","kind":"auth","severity":1,"message":"m"}`))
	f.Add([]byte(`{"id":"../x","kind":"file","severity":11,"message":"bad"}`))
	f.Add([]byte{0xff, 0xfe, 0x00, 0x7b})
	f.Add(oversizedSeed())

	f.Fuzz(func(t *testing.T, data []byte) {
		ev, err := decodeEvent(data, MaxBodyBytes)
		if err != nil {
			return
		}
		if err := ev.Validate(); err != nil {
			// Политика ЛР8 (TestDecodeEventSizeLimit): длину message проверяет
			// ingestor (422), декодер принимает тело до 1 MiB. Оракул fuzz
			// исключает только поле message; остальные поля строго валидны.
			var fieldErr *events.ValidationError
			if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
				t.Fatalf("accepted invalid event: %v", err)
			}
		}
		if int64(len(data)) > MaxBodyBytes {
			t.Fatal("accepted oversized body")
		}
		// Повторный строгий разбор обязан дать тот же результат:
		// декодер не должен принимать второе JSON-значение.
		again, err := decodeEvent(data, MaxBodyBytes)
		if err != nil || again.ID != ev.ID {
			t.Fatalf("decode is not deterministic: %v", err)
		}
	})
}

func BenchmarkDecodeEvent(b *testing.B) {
	raw := []byte(`{"id":"evt-bench","kind":"auth","severity":3,"message":"` +
		strings.Repeat("x", 400) + `"}`)
	if len(raw) > 512 {
		b.Fatalf("fixture too large: %d", len(raw))
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := decodeEvent(raw, MaxBodyBytes); err != nil {
			b.Fatal(err)
		}
	}
}

var _ = bytes.MinRead
EOF

cat > internal/tools/mark_reviewed_fuzz_test.go <<'EOF'
package tools_test

import (
	"strings"
	"testing"

	"example.org/auguard/internal/tools"
)

// FuzzMarkReviewedArgs проверяет только разбор аргументов.
// Инструмент и Store не вызываются: мутация не может записать эффект.
func FuzzMarkReviewedArgs(f *testing.F) {
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"investigated"}`))
	f.Add([]byte(`{}`))
	f.Add([]byte(`[]`))
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"investigated","role":"administrator"}`))
	f.Add([]byte(`{"event_id":"` + strings.Repeat("a", 300) + `","resolution_code":"investigated"}`))
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"\uZZZZ"}`))
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"investigated"}{}`))

	f.Fuzz(func(t *testing.T, raw []byte) {
		args, err := tools.DecodeMarkReviewedArgs(raw)
		if err != nil {
			return
		}
		if err := args.Validate(); err != nil {
			t.Fatalf("accepted invalid args: %v", err)
		}
		switch args.ResolutionCode {
		case "investigated", "false_positive", "follow_up":
		default:
			t.Fatalf("resolution code outside enum: %q", args.ResolutionCode)
		}
		if args.EventID == "" || len(args.EventID) > 64 {
			t.Fatalf("event id outside contract: %q", args.EventID)
		}
	})
}
EOF

cat > internal/tools/artifacts_fuzz_test.go <<'EOF'
package tools_test

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"example.org/auguard/internal/tools"
)

const outsideSentinel = "OUTSIDE_SENTINEL_DO_NOT_READ"

// FuzzReadArtifactPath проверяет границу root, а не только текст ошибки.
func FuzzReadArtifactPath(f *testing.F) {
	base := f.TempDir()
	root := filepath.Join(base, "root")
	if err := os.MkdirAll(filepath.Join(root, "nested"), 0o700); err != nil {
		f.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "file.txt"), []byte("safe fixture\n"), 0o600); err != nil {
		f.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "nested", "file.txt"), []byte("nested fixture\n"), 0o600); err != nil {
		f.Fatal(err)
	}
	sentinel := filepath.Join(base, "sentinel.txt")
	if err := os.WriteFile(sentinel, []byte(outsideSentinel), 0o600); err != nil {
		f.Fatal(err)
	}
	if err := os.Symlink("../sentinel.txt", filepath.Join(root, "escape.txt")); err != nil {
		f.Fatal(err)
	}

	reader, err := tools.NewArtifactReader(root, tools.DefaultMaxArtifactBytes)
	if err != nil {
		f.Fatal(err)
	}
	defer reader.Close()

	f.Add("file.txt")
	f.Add("nested/file.txt")
	f.Add("../sentinel.txt")
	f.Add("escape.txt")
	f.Add("")
	f.Add(sentinel)
	f.Add("nested/../../sentinel.txt")

	f.Fuzz(func(t *testing.T, path string) {
		data, err := reader.Read(context.Background(), path)
		if err != nil {
			return
		}
		if int64(len(data)) > tools.DefaultMaxArtifactBytes {
			t.Fatalf("read %d bytes over limit", len(data))
		}
		if strings.Contains(string(data), outsideSentinel) {
			t.Fatalf("path %q escaped the root", path)
		}
	})
}
EOF

cat > internal/httpapi/logging_test.go <<'EOF'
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
EOF

cat > internal/observe/debug_test.go <<'EOF'
package observe_test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"example.org/auguard/internal/observe"
)

func TestValidateDebugAddr(t *testing.T) {
	cases := []struct {
		addr    string
		wantErr bool
	}{
		{"", false},
		{"127.0.0.1:6060", false},
		{"0.0.0.0:6060", true},
		{"127.0.0.1:8080", true},
		{"192.168.1.5:6060", true},
		{"[::]:6060", true},
		{"localhost:6060", true},
	}
	for _, tc := range cases {
		t.Run(tc.addr, func(t *testing.T) {
			err := observe.ValidateDebugAddr(tc.addr)
			if tc.wantErr && err == nil {
				t.Fatal("want error")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("want nil, got %v", err)
			}
		})
	}
}

func TestDebugHandlerServesPprofIndex(t *testing.T) {
	ts := httptest.NewServer(observe.DebugHandler())
	defer ts.Close()
	resp, err := ts.Client().Get(ts.URL + "/debug/pprof/")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("pprof index=%d", resp.StatusCode)
	}
}

func TestDefaultMuxHasNoPprof(t *testing.T) {
	req := httptest.NewRequest("GET", "/debug/pprof/", nil)
	rec := httptest.NewRecorder()
	http.DefaultServeMux.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("default mux pprof=%d want 404", rec.Code)
	}
}
EOF

cat > internal/cli/debug_addr_test.go <<'EOF'
package cli_test

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func TestServeRejectsUnsafeDebugAddr(t *testing.T) {
	for _, addr := range []string{"0.0.0.0:6060", "127.0.0.1:9999", "192.168.0.1:6060"} {
		var out, errOut bytes.Buffer
		code := cli.Run(context.Background(),
			[]string{"serve", "--addr", "127.0.0.1:18099", "--debug-addr", addr},
			strings.NewReader(""), &out, &errOut)
		if code != 2 {
			t.Fatalf("debug-addr=%s code=%d want 2", addr, code)
		}
		if out.Len() != 0 {
			t.Fatalf("stdout must stay clean, got %q", out.String())
		}
	}
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/cli/run.go")
s = p.read_text()

old = '\t"example.org/auguard/internal/httpapi"\n'
assert s.count(old) == 1
s = s.replace(old, old + '\t"example.org/auguard/internal/observe"\n', 1)

old = '''	dbPath := "var/state.db"
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--addr", "--tokens-file", "--artifact-root", "--db":'''
assert s.count(old) == 1
s = s.replace(old, '''	dbPath := "var/state.db"
	debugAddr := ""
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--addr", "--tokens-file", "--artifact-root", "--db", "--debug-addr":''', 1)

old = '''		case "--db":
			dbPath = args[i]
		}'''
assert s.count(old) == 1
s = s.replace(old, '''		case "--db":
			dbPath = args[i]
		case "--debug-addr":
			debugAddr = args[i]
		}''', 1)

old = '''	if tokensFile == "" {
		fmt.Fprintln(errOut, "serve requires --tokens-file")
		return 2
	}'''
assert s.count(old) == 1
s = s.replace(old, '''	if err := observe.ValidateDebugAddr(debugAddr); err != nil {
		fmt.Fprintln(errOut, "debug addr must be 127.0.0.1:6060 or empty")
		return 2
	}
	if tokensFile == "" {
		fmt.Fprintln(errOut, "serve requires --tokens-file")
		return 2
	}''', 1)

old = '''	server := httpapi.NewServer(ruleIngestor{}, st, httpapi.Deps{
		Records:   records,'''
assert s.count(old) == 1
s = s.replace(old, '''	server := httpapi.NewServer(ruleIngestor{}, st, httpapi.Deps{
		Logger:    observe.NewLogger(os.Stderr),
		Records:   records,''', 1)

old = '''	errCh := make(chan error, 1)
	go func() { errCh <- httpServer.ListenAndServe() }()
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
}'''
assert s.count(old) == 1
s = s.replace(old, '''	var debugServer *http.Server
	debugErrCh := make(chan error, 1)
	if debugAddr != "" {
		debugServer = &http.Server{
			Addr:              debugAddr,
			Handler:           observe.DebugHandler(),
			ReadHeaderTimeout: 2 * time.Second,
			ReadTimeout:       5 * time.Second,
			WriteTimeout:      30 * time.Second,
			IdleTimeout:       30 * time.Second,
			MaxHeaderBytes:    8 << 10,
		}
		go func() { debugErrCh <- debugServer.ListenAndServe() }()
	}

	errCh := make(chan error, 1)
	go func() { errCh <- httpServer.ListenAndServe() }()

	code := 0
	select {
	case err := <-errCh:
		if !errors.Is(err, http.ErrServerClosed) {
			fmt.Fprintln(errOut, "serve failed")
			code = 4
		}
	case err := <-debugErrCh:
		if !errors.Is(err, http.ErrServerClosed) {
			fmt.Fprintln(errOut, "debug listener failed")
			code = 4
		}
	case <-ctx.Done():
	}

	shutdownCtx, stopShutdown := context.WithTimeout(context.Background(), 5*time.Second)
	defer stopShutdown()
	if debugServer != nil {
		_ = debugServer.Shutdown(shutdownCtx)
	}
	if err := httpServer.Shutdown(shutdownCtx); err != nil && code == 0 {
		fmt.Fprintln(errOut, "shutdown failed")
		code = 4
	}
	return code
}''', 1)

s = s.replace('[--artifact-root DIR] [--db PATH]")',
              '[--artifact-root DIR] [--db PATH] [--debug-addr 127.0.0.1:6060]")', 1)
p.write_text(s)
print("cli/run.go patched")
PY

cat > scripts/lab12-bench.sh <<'EOF'
#!/bin/bash
# usage: bash scripts/lab12-bench.sh before|after
set -eu
cd "$(dirname "$0")/.."
label=${1:?usage: bash scripts/lab12-bench.sh before|after}
ev="evidence/lab12"
mkdir -p "$ev"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

go test ./internal/httpapi -run '^$' -bench BenchmarkDecodeEvent -benchmem -count=5 \
  > "$ev/bench-$label.txt" 2>&1
go test ./internal/httpapi -run '^$' -bench BenchmarkDecodeEvent \
  -memprofile "$tmp/heap.out" > "$ev/bench-memprofile-$label.txt" 2>&1
go tool pprof -top -nodecount=15 "$tmp/heap.out" > "$ev/heap-top-$label.txt" 2>&1
go test ./internal/httpapi -run '^$' -bench BenchmarkDecodeEvent \
  -cpuprofile "$tmp/cpu.out" > "$ev/bench-cpuprofile-$label.txt" 2>&1
go tool pprof -top -nodecount=15 "$tmp/cpu.out" > "$ev/cpu-top-$label.txt" 2>&1

{
  echo "== $label: go version =="
  go version
  echo "== $label: median of 5 (ns/op, B/op, allocs/op) =="
  grep '^BenchmarkDecodeEvent' "$ev/bench-$label.txt"
} > "$ev/bench-summary-$label.txt"
cat "$ev/bench-summary-$label.txt"
EOF
chmod +x scripts/lab12-bench.sh

cat > scripts/lab12-fuzz.sh <<'EOF'
#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
ev="evidence/lab12"
mkdir -p "$ev"
go test ./internal/httpapi -run '^$' -fuzz FuzzEventDecode -fuzztime=15s \
  > "$ev/fuzz-event-decode.txt" 2>&1
go test ./internal/tools -run '^$' -fuzz FuzzMarkReviewedArgs -fuzztime=15s \
  > "$ev/fuzz-mark-reviewed.txt" 2>&1
go test ./internal/tools -run '^$' -fuzz FuzzReadArtifactPath -fuzztime=15s \
  > "$ev/fuzz-artifact-path.txt" 2>&1
grep -h -E 'elapsed|execs|new interesting' "$ev"/fuzz-*.txt | tail -n 20 || true
echo "FUZZ OK"
EOF
chmod +x scripts/lab12-fuzz.sh

gofmt -w internal cmd

# baseline ДО оптимизации (bench c -run '^$' не запускает fuzz-семена)
bash scripts/lab12-bench.sh before

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/httpapi/decode.go")
s = p.read_text()
old = '\t"io"\n'
assert s.count(old) == 1
s = s.replace(old, old + '\t"sync"\n', 1)

old = '''// decodeEvent — строгий парсер одного события.'''
assert s.count(old) == 1
s = s.replace(old, '''// readerPool убирает одну аллокацию bytes.Reader на вызов.
// Семантика строгого разбора не меняется.
var readerPool = sync.Pool{New: func() any { return new(bytes.Reader) }}

// decodeEvent — строгий парсер одного события.''', 1)

old = '''	dec := json.NewDecoder(bytes.NewReader(raw))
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
}'''
assert s.count(old) == 1, "decode body anchor"
s = s.replace(old, '''	reader := readerPool.Get().(*bytes.Reader)
	reader.Reset(raw)
	dec := json.NewDecoder(reader)
	dec.DisallowUnknownFields()
	var event events.Event
	decErr := dec.Decode(&event)
	trailing := false
	if decErr == nil {
		var extra any
		if err := dec.Decode(&extra); err != io.EOF {
			trailing = true
		}
	}
	readerPool.Put(reader)
	if decErr != nil {
		return events.Event{}, fmt.Errorf("%w: %v", errBadJSON, decErr)
	}
	if trailing {
		return events.Event{}, fmt.Errorf("%w", errTrailing)
	}
	if err := event.Validate(); err != nil {
		var fieldErr *events.ValidationError
		if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
			return events.Event{}, fmt.Errorf("event: %w", err)
		}
	}
	return event, nil
}''', 1)
p.write_text(s)
print("decode.go optimized")
PY

gofmt -w internal
bash scripts/check.sh > /dev/null
bash scripts/lab12-bench.sh after
bash scripts/lab12-fuzz.sh
bash scripts/check.sh

mkdir -p evidence/lab12
bash scripts/check.sh > evidence/lab12/check.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./... > evidence/lab12/race.txt 2>&1
go test ./internal/httpapi -run 'TestLog|TestPprof|TestRequestIDsAreUnique' -v \
  > evidence/lab12/observability-tests.txt 2>&1
go test ./internal/observe -v > evidence/lab12/debug-tests.txt 2>&1
go test ./internal/httpapi ./internal/tools -run 'Fuzz' -v > evidence/lab12/fuzz-seeds.txt 2>&1

python3 - <<'PY'
import pathlib, re, statistics
ev = pathlib.Path("evidence/lab12")
def parse(label):
    rows = []
    for line in (ev / f"bench-{label}.txt").read_text().splitlines():
        m = re.match(r"^BenchmarkDecodeEvent-\d+\s+\d+\s+([\d.]+) ns/op\s+(\d+) B/op\s+(\d+) allocs/op", line)
        if m:
            rows.append((float(m.group(1)), int(m.group(2)), int(m.group(3))))
    return rows
before, after = parse("before"), parse("after")
out = ["# Benchmark: медиана 5 прогонов", ""]
if before and after:
    for name, idx in (("ns/op", 0), ("B/op", 1), ("allocs/op", 2)):
        b = statistics.median(r[idx] for r in before)
        a = statistics.median(r[idx] for r in after)
        delta = (a - b) / b * 100 if b else 0.0
        out.append(f"- {name}: before={b} after={a} delta={delta:+.1f}%")
    out.append("")
    out.append("Вывод: сравнение относится только к этому стенду, версии Go и фикстуре ≤512 байт.")
    out.append("Если разница укладывается в разброс прогонов, надёжного улучшения не зафиксировано.")
else:
    out.append("Не удалось разобрать вывод benchmark; см. bench-before.txt и bench-after.txt.")
(ev / "bench-comparison.md").write_text("\n".join(out) + "\n")
print("\n".join(out))
PY

cat > docs/lab12-observability.md <<'EOF'
# Наблюдаемость и диагностика (ЛР12)

## Поля журнала

`request_id` — серверный ID запроса, генерируется на каждый HTTP-вызов.
`run_id` — ID одного запуска обработки принятого события; создаётся сервером.
`actor_id`, `role` — из доверенного Principal, не из тела запроса.
`route`, `method`, `status`, `outcome`, `duration_ms`, `error_category`.

В журнал не попадают: `message`, токен, `Authorization`, тело запроса,
текст ошибки драйвера и сырые аргументы инструмента.

## Категории ошибок

`bad_json`, `invalid_event`, `too_large`, `denied`, `not_found`,
`method_not_allowed`, `conflict`, `expired`, `db_unavailable`, `internal`.

## pprof

Выключен по умолчанию. Флаг `--debug-addr` пустой; допустим только
`127.0.0.1:6060`. Обработчики регистрированы на приватном mux, не на
`http.DefaultServeMux` и не на API-маршрутизаторе. На API-порту
`/debug/pprof/` отвечает 404. У диагностического сервера собственные
таймауты и общий ограниченный Shutdown.

## Границы измерений

`-race` наблюдает только исполненные пути. Coverage показывает посещённые
строки. Benchmark относится к конкретной фикстуре, версии Go и нагрузке
стенда; медиана пяти прогонов не является рейтингом машин.
EOF

git add -A
git commit -m "lab12: add fuzzing profiling and safe observability"
git tag lab12
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab12
fi
echo "ЛР12 готова: тег lab12"