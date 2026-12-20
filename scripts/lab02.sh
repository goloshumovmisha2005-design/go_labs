#!/bin/bash
set -euo pipefail

ROOT="$HOME/go-course"
LAB1="$ROOT/lab01"
AU="$ROOT/au_guard"

[ -f "$LAB1/toolchain.txt" ] || { echo "Нет $LAB1/toolchain.txt — сначала ЛР1"; exit 1; }

mkdir -p "$AU"
cd "$AU"
[ -f go.mod ] || env GOENV=off GOTOOLCHAIN=local GOWORK=off go mod init example.org/auguard
[ -d .git ] || git init -b main
git config --local user.name  "Misha Goloshumov"
git config --local user.email "goloshumov.misha2005-design@users.noreply.github.com"

mkdir -p internal/events internal/pipeline internal/config cmd/au-guard scripts evidence/lab01 evidence/lab02
printf '/bin/\n/var/\n' > .gitignore
cp "$LAB1/toolchain.txt" .
cp -a "$LAB1/evidence/." evidence/lab01/

cat > internal/events/event.go <<'EOF'
package events

import (
	"strings"
	"unicode/utf8"
)

type Event struct {
	ID       string `json:"id"`
	Kind     string `json:"kind"`
	Severity int    `json:"severity"`
	Message  string `json:"message"`
	Artifact string `json:"artifact,omitempty"`
}

func (e Event) Validate() error {
	if len(e.ID) < 1 || len(e.ID) > 64 {
		return &ValidationError{Field: "id"}
	}
	for i := 0; i < len(e.ID); i++ {
		c := e.ID[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return &ValidationError{Field: "id"}
		}
	}
	switch e.Kind {
	case "auth", "file", "process":
	default:
		return &ValidationError{Field: "kind"}
	}
	if e.Severity < 0 || e.Severity > 10 {
		return &ValidationError{Field: "severity"}
	}
	if !utf8.ValidString(e.Message) || len(e.Message) > 4096 {
		return &ValidationError{Field: "message"}
	}
	if e.Artifact != "" {
		if len(e.Artifact) > 256 {
			return &ValidationError{Field: "artifact"}
		}
		if strings.HasPrefix(e.Artifact, "/") {
			return &ValidationError{Field: "artifact"}
		}
		if strings.ContainsAny(e.Artifact, "\\\x00") {
			return &ValidationError{Field: "artifact"}
		}
		for _, part := range strings.Split(e.Artifact, "/") {
			if part == ".." {
				return &ValidationError{Field: "artifact"}
			}
		}
	}
	return nil
}
EOF

cat > internal/events/decision.go <<'EOF'
package events

type Decision struct {
	EventID string `json:"event_id"`
	Action  string `json:"action"`
	Reason  string `json:"reason"`
}
EOF

cat > internal/events/errors.go <<'EOF'
package events

import "errors"

var ErrInvalidEvent = errors.New("invalid event")

type ValidationError struct {
	Field string
}

func (e *ValidationError) Error() string {
	return "invalid event field: " + e.Field
}

func (e *ValidationError) Unwrap() error {
	return ErrInvalidEvent
}
EOF

cat > internal/events/event_test.go <<'EOF'
package events_test

import (
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
)

func validEvent() events.Event {
	return events.Event{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"}
}

func TestMessageLimit(t *testing.T) {
	e := validEvent()
	e.Message = strings.Repeat("a", 4096)
	if err := e.Validate(); err != nil {
		t.Fatalf("4096 bytes must be valid: %v", err)
	}
	e.Message += "a"
	err := e.Validate()
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("want invalid event, got %v", err)
	}
	var fieldErr *events.ValidationError
	if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
		t.Fatalf("want message field error, got %v", err)
	}
}

func TestValidateBoundaries(t *testing.T) {
	cases := []struct {
		name    string
		mutate  func(*events.Event)
		wantErr bool
		field   string
	}{
		{"id empty", func(e *events.Event) { e.ID = "" }, true, "id"},
		{"id 64", func(e *events.Event) { e.ID = strings.Repeat("a", 64) }, false, ""},
		{"id 65", func(e *events.Event) { e.ID = strings.Repeat("a", 65) }, true, "id"},
		{"id space", func(e *events.Event) { e.ID = "bad id" }, true, "id"},
		{"id cyrillic", func(e *events.Event) { e.ID = "буква" }, true, "id"},
		{"kind auth", func(e *events.Event) { e.Kind = "auth" }, false, ""},
		{"kind file", func(e *events.Event) { e.Kind = "file" }, false, ""},
		{"kind process", func(e *events.Event) { e.Kind = "process" }, false, ""},
		{"kind unknown", func(e *events.Event) { e.Kind = "network" }, true, "kind"},
		{"severity 0", func(e *events.Event) { e.Severity = 0 }, false, ""},
		{"severity 10", func(e *events.Event) { e.Severity = 10 }, false, ""},
		{"severity -1", func(e *events.Event) { e.Severity = -1 }, true, "severity"},
		{"severity 11", func(e *events.Event) { e.Severity = 11 }, true, "severity"},
		{"message 4096 ascii", func(e *events.Event) { e.Message = strings.Repeat("a", 4096) }, false, ""},
		{"message 4097 ascii", func(e *events.Event) { e.Message = strings.Repeat("a", 4097) }, true, "message"},
		{"message 2048 cyr", func(e *events.Event) { e.Message = strings.Repeat("я", 2048) }, false, ""},
		{"message 2049 cyr", func(e *events.Event) { e.Message = strings.Repeat("я", 2049) }, true, "message"},
		{"message bad utf8", func(e *events.Event) { e.Message = string([]byte{0xff, 0xfe}) }, true, "message"},
		{"artifact empty", func(e *events.Event) { e.Artifact = "" }, false, ""},
		{"artifact nested", func(e *events.Event) { e.Artifact = "reports/a.json" }, false, ""},
		{"artifact 256", func(e *events.Event) { e.Artifact = strings.Repeat("a", 256) }, false, ""},
		{"artifact 257", func(e *events.Event) { e.Artifact = strings.Repeat("a", 257) }, true, "artifact"},
		{"artifact absolute", func(e *events.Event) { e.Artifact = "/tmp/a" }, true, "artifact"},
		{"artifact dotdot", func(e *events.Event) { e.Artifact = ".." }, true, "artifact"},
		{"artifact leading dotdot", func(e *events.Event) { e.Artifact = "../a" }, true, "artifact"},
		{"artifact inner dotdot", func(e *events.Event) { e.Artifact = "a/../b" }, true, "artifact"},
		{"artifact backslash", func(e *events.Event) { e.Artifact = "a\\b" }, true, "artifact"},
		{"artifact null byte", func(e *events.Event) { e.Artifact = "a\x00b" }, true, "artifact"},
		{"artifact a..b ok", func(e *events.Event) { e.Artifact = "a..b" }, false, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := validEvent()
			tc.mutate(&e)
			err := e.Validate()
			if !tc.wantErr {
				if err != nil {
					t.Fatalf("want valid, got %v", err)
				}
				return
			}
			if !errors.Is(err, events.ErrInvalidEvent) {
				t.Fatalf("want ErrInvalidEvent, got %v", err)
			}
			var fe *events.ValidationError
			if !errors.As(err, &fe) || fe.Field != tc.field {
				t.Fatalf("want field %q, got %v", tc.field, err)
			}
		})
	}
}

func TestErrorDoesNotLeakMessage(t *testing.T) {
	e := validEvent()
	e.Message = "PRIVATE_TEST_MARKER"
	e.Severity = 99
	err := e.Validate()
	if err == nil {
		t.Fatal("want invalid event")
	}
	if strings.Contains(err.Error(), "PRIVATE_TEST_MARKER") {
		t.Fatal("error must not contain message payload")
	}
}
EOF

cat > internal/pipeline/interfaces.go <<'EOF'
package pipeline

import (
	"context"

	"example.org/auguard/internal/events"
)

type EventSource interface {
	Next(context.Context) (events.Event, error)
}

type EventHandler interface {
	Handle(context.Context, events.Event) (events.Decision, error)
}
EOF

cat > internal/pipeline/slice_source.go <<'EOF'
package pipeline

import (
	"context"
	"io"

	"example.org/auguard/internal/events"
)

type SliceSource struct {
	items []events.Event
	index int
}

func NewSliceSource(items []events.Event) *SliceSource {
	owned := append([]events.Event(nil), items...)
	return &SliceSource{items: owned}
}

func (s *SliceSource) Next(ctx context.Context) (events.Event, error) {
	if err := ctx.Err(); err != nil {
		return events.Event{}, err
	}
	if s.index >= len(s.items) {
		return events.Event{}, io.EOF
	}
	event := s.items[s.index]
	s.index++
	return event, nil
}

var _ EventSource = (*SliceSource)(nil)
EOF

cat > internal/pipeline/slice_source_test.go <<'EOF'
package pipeline_test

import (
	"context"
	"errors"
	"io"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func twoEvents() []events.Event {
	return []events.Event{
		{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"},
		{ID: "demo_2", Kind: "file", Severity: 7, Message: "fixture"},
	}
}

func TestSliceSourceOrderAndEOF(t *testing.T) {
	src := pipeline.NewSliceSource(twoEvents())
	ctx := context.Background()

	first, err := src.Next(ctx)
	if err != nil || first.ID != "demo_1" {
		t.Fatalf("first: got (%+v, %v)", first, err)
	}
	second, err := src.Next(ctx)
	if err != nil || second.ID != "demo_2" {
		t.Fatalf("second: got (%+v, %v)", second, err)
	}
	for i := 0; i < 2; i++ {
		if _, err := src.Next(ctx); !errors.Is(err, io.EOF) {
			t.Fatalf("call %d: want io.EOF, got %v", i+3, err)
		}
	}
}

func TestSliceSourceOwnsCopy(t *testing.T) {
	items := twoEvents()
	src := pipeline.NewSliceSource(items)
	items[0].ID = "mutated"

	got, err := src.Next(context.Background())
	if err != nil || got.ID != "demo_1" {
		t.Fatalf("source must keep own copy, got (%+v, %v)", got, err)
	}
}

func TestSliceSourceCancelledKeepsIndex(t *testing.T) {
	src := pipeline.NewSliceSource(twoEvents())

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := src.Next(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("want context.Canceled, got %v", err)
	}

	got, err := src.Next(context.Background())
	if err != nil || got.ID != "demo_1" {
		t.Fatalf("after cancel want demo_1, got (%+v, %v)", got, err)
	}
}
EOF

cat > internal/pipeline/rule_handler.go <<'EOF'
package pipeline

import (
	"context"
	"fmt"

	"example.org/auguard/internal/events"
)

type RuleHandler struct{}

func (RuleHandler) Handle(
	ctx context.Context, e events.Event,
) (events.Decision, error) {
	if err := ctx.Err(); err != nil {
		return events.Decision{}, fmt.Errorf("handle event: %w", err)
	}
	if err := e.Validate(); err != nil {
		return events.Decision{}, fmt.Errorf("handle event: %w", err)
	}
	decision := events.Decision{
		EventID: e.ID,
		Action:  "observe",
		Reason:  "low_severity",
	}
	if e.Severity >= 7 {
		decision.Action = "review"
		decision.Reason = "high_severity"
	}
	return decision, nil
}

var _ EventHandler = RuleHandler{}
EOF

cat > internal/pipeline/rule_handler_test.go <<'EOF'
package pipeline_test

import (
	"context"
	"errors"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func TestRuleHandlerDecisions(t *testing.T) {
	cases := []struct {
		name       string
		severity   int
		wantAction string
		wantReason string
	}{
		{"severity 2", 2, "observe", "low_severity"},
		{"severity 6", 6, "observe", "low_severity"},
		{"severity 7", 7, "review", "high_severity"},
		{"severity 9", 9, "review", "high_severity"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := events.Event{ID: "demo_1", Kind: "auth", Severity: tc.severity, Message: "fixture"}
			d, err := pipeline.RuleHandler{}.Handle(context.Background(), e)
			if err != nil {
				t.Fatalf("handle: %v", err)
			}
			if d.EventID != e.ID {
				t.Fatalf("event id: got %q want %q", d.EventID, e.ID)
			}
			if d.Action != tc.wantAction || d.Reason != tc.wantReason {
				t.Fatalf("got (%q,%q) want (%q,%q)", d.Action, d.Reason, tc.wantAction, tc.wantReason)
			}
		})
	}
}

func TestRuleHandlerRejectsInvalidSeverity(t *testing.T) {
	e := events.Event{ID: "demo_1", Kind: "auth", Severity: 99, Message: "fixture"}
	d, err := pipeline.RuleHandler{}.Handle(context.Background(), e)
	if err == nil {
		t.Fatal("want error")
	}
	if (d != events.Decision{}) {
		t.Fatalf("want zero decision, got %+v", d)
	}
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("want ErrInvalidEvent, got %v", err)
	}
	var fe *events.ValidationError
	if !errors.As(err, &fe) || fe.Field != "severity" {
		t.Fatalf("want severity field, got %v", err)
	}
}

func TestRuleHandlerCancelledContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	e := events.Event{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"}
	d, err := pipeline.RuleHandler{}.Handle(ctx, e)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("want context.Canceled, got %v", err)
	}
	if (d != events.Decision{}) {
		t.Fatalf("want zero decision, got %+v", d)
	}
}
EOF

cat > internal/config/config.go <<'EOF'
package config

import (
	"errors"
	"fmt"
	"time"
)

type Config struct {
	Workers      int
	Queue        int
	MaxLineBytes int
	MaxEvents    int
	Timeout      time.Duration
}

var ErrInvalidConfig = errors.New("invalid config")

func Default() Config {
	return Config{
		Workers:      4,
		Queue:        8,
		MaxLineBytes: 65536,
		MaxEvents:    1000,
		Timeout:      5 * time.Second,
	}
}

func (c Config) Validate() error {
	if c.Workers < 1 || c.Workers > 16 {
		return fmt.Errorf("config workers: %w", ErrInvalidConfig)
	}
	if c.Queue < 1 || c.Queue > 64 {
		return fmt.Errorf("config queue: %w", ErrInvalidConfig)
	}
	if c.MaxLineBytes < 128 || c.MaxLineBytes > 65536 {
		return fmt.Errorf("config max line bytes: %w", ErrInvalidConfig)
	}
	if c.MaxEvents < 1 || c.MaxEvents > 1000 {
		return fmt.Errorf("config max events: %w", ErrInvalidConfig)
	}
	if c.Timeout < 100*time.Millisecond || c.Timeout > 30*time.Second {
		return fmt.Errorf("config timeout: %w", ErrInvalidConfig)
	}
	return nil
}
EOF

cat > internal/config/config_test.go <<'EOF'
package config_test

import (
	"testing"
	"time"

	"example.org/auguard/internal/config"
)

func TestDefaultValid(t *testing.T) {
	if err := config.Default().Validate(); err != nil {
		t.Fatalf("default config must be valid: %v", err)
	}
}

func TestFieldRanges(t *testing.T) {
	cases := []struct {
		name    string
		mutate  func(*config.Config)
		wantErr bool
	}{
		{"workers min", func(c *config.Config) { c.Workers = 1 }, false},
		{"workers max", func(c *config.Config) { c.Workers = 16 }, false},
		{"workers below", func(c *config.Config) { c.Workers = 0 }, true},
		{"workers above", func(c *config.Config) { c.Workers = 17 }, true},
		{"queue min", func(c *config.Config) { c.Queue = 1 }, false},
		{"queue max", func(c *config.Config) { c.Queue = 64 }, false},
		{"queue below", func(c *config.Config) { c.Queue = 0 }, true},
		{"queue above", func(c *config.Config) { c.Queue = 65 }, true},
		{"maxline min", func(c *config.Config) { c.MaxLineBytes = 128 }, false},
		{"maxline max", func(c *config.Config) { c.MaxLineBytes = 65536 }, false},
		{"maxline below", func(c *config.Config) { c.MaxLineBytes = 127 }, true},
		{"maxline above", func(c *config.Config) { c.MaxLineBytes = 65537 }, true},
		{"maxevents min", func(c *config.Config) { c.MaxEvents = 1 }, false},
		{"maxevents max", func(c *config.Config) { c.MaxEvents = 1000 }, false},
		{"maxevents below", func(c *config.Config) { c.MaxEvents = 0 }, true},
		{"maxevents above", func(c *config.Config) { c.MaxEvents = 1001 }, true},
		{"timeout min", func(c *config.Config) { c.Timeout = 100 * time.Millisecond }, false},
		{"timeout max", func(c *config.Config) { c.Timeout = 30 * time.Second }, false},
		{"timeout below", func(c *config.Config) { c.Timeout = 99 * time.Millisecond }, true},
		{"timeout above", func(c *config.Config) { c.Timeout = 30*time.Second + time.Nanosecond }, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := config.Default()
			tc.mutate(&c)
			err := c.Validate()
			if tc.wantErr && err == nil {
				t.Fatal("want error, got nil")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("want valid, got %v", err)
			}
		})
	}
}
EOF

cat > cmd/au-guard/process.go <<'EOF'
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"example.org/auguard/internal/pipeline"
)

func process(ctx context.Context, source pipeline.EventSource,
	handler pipeline.EventHandler, out io.Writer) error {
	encoder := json.NewEncoder(out)
	for {
		event, err := source.Next(ctx)
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read event: %w", err)
		}
		decision, err := handler.Handle(ctx, event)
		if err != nil {
			return err
		}
		if err := encoder.Encode(decision); err != nil {
			return fmt.Errorf("write decision: %w", err)
		}
	}
}
EOF

cat > cmd/au-guard/main.go <<'EOF'
package main

import (
	"context"
	"fmt"
	"os"

	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func run() int {
	cfg := config.Default()
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(os.Stderr, "invalid config")
		return 2
	}
	ctx, cancel := context.WithTimeout(context.Background(), cfg.Timeout)
	defer cancel()

	source := pipeline.NewSliceSource([]events.Event{
		{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"},
		{ID: "demo_2", Kind: "file", Severity: 7, Message: "fixture"},
	})
	if err := process(ctx, source, pipeline.RuleHandler{}, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "processing failed")
		return 1
	}
	return 0
}

func main() {
	os.Exit(run())
}
EOF

cat > cmd/au-guard/main_test.go <<'EOF'
package main

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

type testHandler struct{}

func (testHandler) Handle(ctx context.Context, e events.Event) (events.Decision, error) {
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "test_rule"}, nil
}

func TestProcessUsesInjectedHandler(t *testing.T) {
	src := pipeline.NewSliceSource([]events.Event{
		{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"},
	})
	var buf bytes.Buffer
	if err := process(context.Background(), src, testHandler{}, &buf); err != nil {
		t.Fatalf("process: %v", err)
	}
	if !strings.Contains(buf.String(), `"reason":"test_rule"`) {
		t.Fatalf("want test_rule in output, got %q", buf.String())
	}
}

func TestProcessEmptySource(t *testing.T) {
	src := pipeline.NewSliceSource(nil)
	var buf bytes.Buffer
	if err := process(context.Background(), src, testHandler{}, &buf); err != nil {
		t.Fatalf("process: %v", err)
	}
	if buf.Len() != 0 {
		t.Fatalf("want empty output, got %q", buf.String())
	}
}
EOF

cat > scripts/check.sh <<'EOF'
#!/bin/bash
set -eu

cd "$(dirname "$0")/.."

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=
export GOOS=linux
export GOARCH=amd64
export GOAMD64=v1
export CGO_ENABLED=0
export GOPROXY=off
export GOTELEMETRY=off
unset GOROOT GOEXPERIMENT

expected=$(cat toolchain.txt)
actual=$(go version)
if [ "$actual" != "$expected" ]; then
  printf 'Toolchain mismatch: expected [%s], got [%s]\n' "$expected" "$actual" >&2
  exit 1
fi

lab_cache=$(mktemp -d)
trap 'rm -rf -- "$lab_cache"' 0
export GOCACHE="$lab_cache"

unformatted=$(gofmt -l cmd internal)
if [ -n "$unformatted" ]; then
  printf 'Run gofmt for:\n%s\n' "$unformatted" >&2
  exit 1
fi

go vet ./...
go test -count=1 ./...
mkdir -p bin
go build -trimpath -buildvcs=false -o bin/au-guard ./cmd/au-guard

expected_output=$(printf '%s\n%s' \
  '{"event_id":"demo_1","action":"observe","reason":"low_severity"}' \
  '{"event_id":"demo_2","action":"review","reason":"high_severity"}')
actual_output=$(./bin/au-guard)
if [ "$actual_output" != "$expected_output" ]; then
  printf 'Unexpected program output:\n%s\n' "$actual_output" >&2
  exit 1
fi
printf '%s\n' "$actual_output"
printf 'CHECK OK\n'
EOF
chmod +x scripts/check.sh

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab02
bash scripts/check.sh > evidence/lab02/check.txt 2>&1
./bin/au-guard > evidence/lab02/decisions.jsonl

git add -A
git commit -m "lab02: add event contracts and modular core"
git tag lab02

if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab02
fi

echo "ЛР2 готова: тег lab02"