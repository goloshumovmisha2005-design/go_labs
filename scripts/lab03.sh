#!/bin/bash
set -euo pipefail

AU="$HOME/go-course/au_guard"
cd "$AU"

mkdir -p internal/cli testdata evidence/lab03

cat > internal/pipeline/jsonl_source.go <<'EOF'
package pipeline

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"example.org/auguard/internal/events"
)

var (
	ErrTrailingJSON = errors.New("trailing json value")
	ErrLineTooLong  = errors.New("line too long")
	ErrEmptyLine    = errors.New("empty line")
	ErrMaxEvents    = errors.New("max events exceeded")
)

type JSONLSource struct {
	reader       *bufio.Reader
	maxLineBytes int
	maxEvents    int
	count        int
	line         int
}

func NewJSONLSource(r io.Reader, maxLineBytes, maxEvents int) *JSONLSource {
	return &JSONLSource{
		reader:       bufio.NewReader(r),
		maxLineBytes: maxLineBytes,
		maxEvents:    maxEvents,
	}
}

func (s *JSONLSource) Next(ctx context.Context) (events.Event, error) {
	if err := ctx.Err(); err != nil {
		return events.Event{}, err
	}
	if s.count >= s.maxEvents {
		return events.Event{}, ErrMaxEvents
	}
	line, err := s.readLine()
	if err != nil {
		return events.Event{}, err
	}
	s.line++
	if len(line) == 0 {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, ErrEmptyLine)
	}
	dec := json.NewDecoder(bytes.NewReader(line))
	dec.DisallowUnknownFields()
	var event events.Event
	if err := dec.Decode(&event); err != nil {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, ErrTrailingJSON)
	}
	if err := event.Validate(); err != nil {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, err)
	}
	s.count++
	return event, nil
}

func (s *JSONLSource) readLine() ([]byte, error) {
	var buf []byte
	for {
		b, err := s.reader.ReadByte()
		if err == io.EOF {
			if len(buf) == 0 {
				return nil, io.EOF
			}
			return buf, nil
		}
		if err != nil {
			return nil, err
		}
		if b == '\n' {
			if len(buf) > 0 && buf[len(buf)-1] == '\r' {
				buf = buf[:len(buf)-1]
			}
			return buf, nil
		}
		buf = append(buf, b)
		if len(buf) > s.maxLineBytes {
			return nil, ErrLineTooLong
		}
	}
}

var _ EventSource = (*JSONLSource)(nil)
EOF

cat > internal/cli/run.go <<'EOF'
package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func Run(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 || args[0] != "ingest" {
		fmt.Fprintln(errOut, "usage: au-guard ingest [--input -|FILE] [--workers N] [--queue N] [--max-events N] [--timeout D]")
		return 2
	}
	cfg := config.Default()
	input := "-"
	for i := 1; i < len(args); i++ {
		arg := args[i]
		var val string
		switch arg {
		case "--input", "--workers", "--queue", "--max-events", "--timeout":
			if i+1 >= len(args) {
				fmt.Fprintf(errOut, "missing value for %s\n", arg)
				return 2
			}
			i++
			val = args[i]
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", arg)
			return 2
		}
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
	handler := pipeline.RuleHandler{}
	enc := json.NewEncoder(out)
	for {
		event, err := src.Next(runCtx)
		if errors.Is(err, io.EOF) {
			return 0
		}
		if err != nil {
			return classify(runCtx, err, errOut, "read event")
		}
		decision, err := handler.Handle(runCtx, event)
		if err != nil {
			return classify(runCtx, err, errOut, "handle event")
		}
		if err := enc.Encode(decision); err != nil {
			return classify(runCtx, err, errOut, "write decision")
		}
	}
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
	if errors.Is(err, events.ErrInvalidEvent) ||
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

cat > internal/cli/run_test.go <<'EOF'
package cli_test

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func runCLI(t *testing.T, input string, args ...string) (int, string, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	code := cli.Run(context.Background(), args, strings.NewReader(input), &out, &errOut)
	return code, out.String(), errOut.String()
}

const twoValid = `{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}
{"id":"demo_2","kind":"file","severity":7,"message":"fixture"}
`

func TestTwoValidEvents(t *testing.T) {
	code, out, errOut := runCLI(t, twoValid, "ingest")
	if code != 0 {
		t.Fatalf("code=%d err=%s", code, errOut)
	}
	want := `{"event_id":"demo_1","action":"observe","reason":"low_severity"}
{"event_id":"demo_2","action":"review","reason":"high_severity"}
`
	if out != want {
		t.Fatalf("out=%q want %q", out, want)
	}
	if errOut != "" {
		t.Fatalf("stderr must be empty, got %q", errOut)
	}
}

func TestEmptyInput(t *testing.T) {
	code, out, _ := runCLI(t, "", "ingest")
	if code != 0 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestUnknownField(t *testing.T) {
	code, out, errOut := runCLI(t, `{"id":"x","kind":"auth","severity":1,"message":"m","role":"admin"}`+"\n", "ingest")
	if code != 3 || out != "" || errOut == "" {
		t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
	}
}

func TestBrokenJSON(t *testing.T) {
	code, out, _ := runCLI(t, "{not json}\n", "ingest")
	if code != 3 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestTwoObjectsOneLine(t *testing.T) {
	code, out, _ := runCLI(t, `{"id":"a","kind":"auth","severity":1,"message":"m"}{"id":"b","kind":"auth","severity":1,"message":"m"}`+"\n", "ingest")
	if code != 3 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestSeverity11(t *testing.T) {
	code, out, _ := runCLI(t, `{"id":"a","kind":"auth","severity":11,"message":"m"}`+"\n", "ingest")
	if code != 3 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestLineBoundary(t *testing.T) {
	prefix := `{"id":"a","kind":"auth","severity":1,"message":"`
	suffix := `"}`
	base := len(prefix) + len(suffix)
	okLine := prefix + strings.Repeat("a", 65536-base) + suffix
	if len(okLine) != 65536 {
		t.Fatalf("ok line len=%d", len(okLine))
	}
	src := pipeline.NewJSONLSource(strings.NewReader(okLine+"\n"), 65536, 1000)
	_, err := src.Next(context.Background())
	if err == nil || errors.Is(err, pipeline.ErrLineTooLong) {
		t.Fatalf("65536 must reach parsing: err=%v", err)
	}
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("65536 must fail on domain validation: err=%v", err)
	}
	badLine := prefix + strings.Repeat("a", 65537-base) + suffix
	src = pipeline.NewJSONLSource(strings.NewReader(badLine+"\n"), 65536, 1000)
	_, err = src.Next(context.Background())
	if !errors.Is(err, pipeline.ErrLineTooLong) {
		t.Fatalf("65537 must fail with ErrLineTooLong: err=%v", err)
	}
}

func TestUnknownCommand(t *testing.T) {
	code, _, _ := runCLI(t, "", "serve")
	if code != 2 {
		t.Fatalf("code=%d", code)
	}
}

func TestInvalidWorkers(t *testing.T) {
	code, _, _ := runCLI(t, "", "ingest", "--workers", "0")
	if code != 2 {
		t.Fatalf("code=%d", code)
	}
}

func TestMissingFile(t *testing.T) {
	code, _, errOut := runCLI(t, "", "ingest", "--input", "/no/such/file.jsonl")
	if code != 4 || errOut == "" {
		t.Fatalf("code=%d err=%q", code, errOut)
	}
}

func TestMaxEventsLimit(t *testing.T) {
	code, out, _ := runCLI(t, twoValid, "ingest", "--max-events", "1")
	if code != 3 {
		t.Fatalf("code=%d", code)
	}
	if !strings.Contains(out, `"event_id":"demo_1"`) || strings.Contains(out, "demo_2") {
		t.Fatalf("partial output expected, got %q", out)
	}
}

func TestPartialOutputOnBadSecondLine(t *testing.T) {
	input := `{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}
{broken}
`
	code, out, errOut := runCLI(t, input, "ingest")
	if code != 3 {
		t.Fatalf("code=%d", code)
	}
	if !strings.Contains(out, `"event_id":"demo_1"`) {
		t.Fatalf("first decision must remain, got %q", out)
	}
	if errOut == "" {
		t.Fatal("stderr must describe failure")
	}
}
EOF

cat > internal/events/severity_boundary_test.go <<'EOF'
package events_test

import (
	"context"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func TestSeveritySixSevenBoundary(t *testing.T) {
	for _, tc := range []struct {
		sev    int
		action string
	}{
		{6, "observe"},
		{7, "review"},
	} {
		e := events.Event{ID: "b", Kind: "auth", Severity: tc.sev, Message: "m"}
		d, err := pipeline.RuleHandler{}.Handle(context.Background(), e)
		if err != nil {
			t.Fatalf("sev %d: %v", tc.sev, err)
		}
		if d.Action != tc.action {
			t.Fatalf("sev %d: action=%s want %s", tc.sev, d.Action, tc.action)
		}
	}
}
EOF

cat > testdata/events.jsonl <<'EOF'
{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}
{"id":"demo_2","kind":"file","severity":7,"message":"fixture"}
EOF

cat > testdata/bad.jsonl <<'EOF'
{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}
{broken}
EOF

cat > cmd/au-guard/main.go <<'EOF'
package main

import (
	"context"
	"os"

	"example.org/auguard/internal/cli"
)

func main() {
	os.Exit(cli.Run(context.Background(), os.Args[1:], os.Stdin, os.Stdout, os.Stderr))
}
EOF

rm -f cmd/au-guard/process.go cmd/au-guard/main_test.go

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
actual_output=$(./bin/au-guard ingest --input testdata/events.jsonl)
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

mkdir -p evidence/lab03
bash scripts/check.sh > evidence/lab03/check.txt 2>&1
./bin/au-guard ingest --input testdata/events.jsonl > evidence/lab03/good.jsonl
set +e
./bin/au-guard ingest --input testdata/bad.jsonl > evidence/lab03/bad.stdout 2> evidence/lab03/bad.stderr
echo $? > evidence/lab03/bad.exitcode
prefix='{"id":"a","kind":"auth","severity":1,"message":"'
python3 - "$prefix" > evidence/lab03/oversize.jsonl <<'PY'
import sys
prefix = sys.argv[1]
suffix = '"}'
pad = 65537 - len(prefix) - len(suffix)
sys.stdout.write(prefix + "a"*pad + suffix + "\n")
PY
./bin/au-guard ingest < evidence/lab03/oversize.jsonl > evidence/lab03/oversize.stdout 2> evidence/lab03/oversize.stderr
echo $? > evidence/lab03/oversize.exitcode
set -e

git add -A
git commit -m "lab03: add streaming ingest CLI"
git tag lab03

if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab03
fi

echo "ЛР3 готова: тег lab03"
echo "oversize exit code (ожидается 3): $(cat evidence/lab03/oversize.exitcode)"