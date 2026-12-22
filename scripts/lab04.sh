#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/cli/run.go ] || { echo "Сначала ЛР3"; exit 1; }

cat > internal/pipeline/interfaces.go <<'EOF'
package pipeline

import (
	"context"
	"errors"

	"example.org/auguard/internal/events"
)

// ErrRejected помечает отказ доменной валидации на стороне источника.
var ErrRejected = errors.New("event rejected")

type EventSource interface {
	Next(context.Context) (events.Event, error)
}

type EventHandler interface {
	Handle(context.Context, events.Event) (events.Decision, error)
}
EOF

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
		return events.Event{}, fmt.Errorf("line %d: %w: %w", s.line, ErrRejected, err)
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

cat > internal/pipeline/pool.go <<'EOF'
package pipeline

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"

	"example.org/auguard/internal/events"
)

type job struct {
	index int
	event events.Event
}

type result struct {
	index    int
	decision events.Decision
	err      error
}

type Stats struct {
	Read      int
	Succeeded int
	Rejected  int
	Failed    int
	MaxActive int
}

type producerSummary struct {
	Read     int
	Rejected int
}

var ErrInvalidPoolConfig = errors.New("invalid pool config")

// Process выполняет ограниченный fan-out/fan-in конвейер.
// jobs закрывает producer, results — горутина, дождавшаяся всех workers.
// emit вызывает только координатор, строго в порядке входных индексов.
func Process(
	ctx context.Context,
	src EventSource,
	handler EventHandler,
	workers, queue int,
	emit func(events.Decision) error,
) (Stats, error) {
	var stats Stats
	if src == nil || handler == nil || emit == nil {
		return stats, fmt.Errorf("pool arguments: %w", ErrInvalidPoolConfig)
	}
	if workers < 1 || workers > 16 {
		return stats, fmt.Errorf("pool workers: %w", ErrInvalidPoolConfig)
	}
	if queue < 1 || queue > 64 {
		return stats, fmt.Errorf("pool queue: %w", ErrInvalidPoolConfig)
	}

	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	jobs := make(chan job, queue)
	results := make(chan result, workers)
	permits := make(chan struct{}, workers+queue)
	summaries := make(chan producerSummary, 1)
	producerDone := make(chan struct{})
	closerDone := make(chan struct{})
	stopCh := make(chan struct{})

	var errMu sync.Mutex
	var firstError error
	var failOnce sync.Once
	record := func(err error) {
		failOnce.Do(func() {
			errMu.Lock()
			firstError = err
			errMu.Unlock()
		})
	}
	fail := func(err error) {
		failOnce.Do(func() {
			errMu.Lock()
			firstError = err
			errMu.Unlock()
			close(stopCh)
			cancel()
		})
	}
	cause := func() error {
		errMu.Lock()
		defer errMu.Unlock()
		return firstError
	}

	var active, maxActive int64

	go func() {
		defer close(producerDone)
		defer close(jobs)
		var summary producerSummary
		defer func() { summaries <- summary }()
		index := 0
		for {
			select {
			case permits <- struct{}{}:
			case <-runCtx.Done():
				return
			}
			ev, err := src.Next(runCtx)
			if err != nil {
				<-permits
				if errors.Is(err, ErrRejected) {
					summary.Rejected++
				}
				if errors.Is(err, io.EOF) {
					return
				}
				if runCtx.Err() != nil {
					return
				}
				record(err)
				return
			}
			summary.Read++
			select {
			case jobs <- job{index: index, event: ev}:
				index++
			case <-runCtx.Done():
				<-permits
				return
			}
		}
	}()

	var wg sync.WaitGroup
	wg.Add(workers)
	for i := 0; i < workers; i++ {
		go func() {
			defer wg.Done()
			for {
				select {
				case <-runCtx.Done():
					return
				case j, ok := <-jobs:
					if !ok {
						return
					}
					cur := atomic.AddInt64(&active, 1)
					for {
						old := atomic.LoadInt64(&maxActive)
						if cur <= old || atomic.CompareAndSwapInt64(&maxActive, old, cur) {
							break
						}
					}
					d, err := handler.Handle(runCtx, j.event)
					atomic.AddInt64(&active, -1)
					select {
					case results <- result{index: j.index, decision: d, err: err}:
					case <-runCtx.Done():
						return
					}
				}
			}
		}()
	}

	go func() {
		defer close(closerDone)
		wg.Wait()
		close(results)
	}()

	pending := make(map[int]events.Decision)
	next := 0
	stopped := false
	collecting := true
	for collecting {
		if stopped {
			for range results {
				<-permits
			}
			break
		}
		select {
		case <-stopCh:
			stopped = true
		case r, ok := <-results:
			if !ok {
				collecting = false
				break
			}
			if r.err != nil {
				fail(r.err)
				stopped = true
				<-permits
				continue
			}
			pending[r.index] = r.decision
			for {
				d, ok := pending[next]
				if !ok {
					break
				}
				if err := emit(d); err != nil {
					fail(err)
					stopped = true
					delete(pending, next)
					<-permits
					break
				}
				stats.Succeeded++
				delete(pending, next)
				next++
				<-permits
			}
		}
	}

	<-closerDone
	<-producerDone
	summary := <-summaries
	stats.Read = summary.Read
	stats.Rejected = summary.Rejected
	stats.MaxActive = int(atomic.LoadInt64(&maxActive))

	err := cause()
	if err == nil {
		err = ctx.Err()
	}
	if err != nil &&
		!errors.Is(err, ErrRejected) &&
		!errors.Is(err, context.Canceled) &&
		!errors.Is(err, context.DeadlineExceeded) {
		stats.Failed = 1
	}
	return stats, err
}
EOF

cat > internal/pipeline/pool_test.go <<'EOF'
package pipeline_test

import (
	"context"
	"errors"
	"fmt"
	"io"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

type handlerFunc func(context.Context, events.Event) (events.Decision, error)

func (f handlerFunc) Handle(ctx context.Context, e events.Event) (events.Decision, error) {
	return f(ctx, e)
}

func mkEvents(n int) []events.Event {
	out := make([]events.Event, 0, n)
	for i := 0; i < n; i++ {
		out = append(out, events.Event{
			ID: fmt.Sprintf("e%04d", i+1), Kind: "auth", Severity: 1, Message: "x",
		})
	}
	return out
}

type countingSource struct {
	items []events.Event
	pos   int
	reads int64
	errAt int
	err   error
}

func (s *countingSource) Next(ctx context.Context) (events.Event, error) {
	if err := ctx.Err(); err != nil {
		return events.Event{}, err
	}
	if s.errAt >= 0 && s.pos == s.errAt {
		return events.Event{}, s.err
	}
	if s.pos >= len(s.items) {
		return events.Event{}, io.EOF
	}
	e := s.items[s.pos]
	s.pos++
	atomic.AddInt64(&s.reads, 1)
	return e, nil
}

type collector struct {
	mu  sync.Mutex
	got []string
}

func (c *collector) emit(d events.Decision) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.got = append(c.got, d.EventID)
	return nil
}

func (c *collector) ids() []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]string(nil), c.got...)
}

func okHandler(ctx context.Context, e events.Event) (events.Decision, error) {
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "low_severity"}, nil
}

func wantOrder(t *testing.T, got []string, n int) {
	t.Helper()
	if len(got) != n {
		t.Fatalf("emitted %d, want %d", len(got), n)
	}
	for i, id := range got {
		if want := fmt.Sprintf("e%04d", i+1); id != want {
			t.Fatalf("position %d: got %s want %s", i, id, want)
		}
	}
}

func runPool(t *testing.T, ctx context.Context, src pipeline.EventSource,
	h pipeline.EventHandler, workers, queue int, emit func(events.Decision) error,
) (pipeline.Stats, error) {
	t.Helper()
	type out struct {
		s   pipeline.Stats
		err error
	}
	done := make(chan out, 1)
	go func() {
		s, err := pipeline.Process(ctx, src, h, workers, queue, emit)
		done <- out{s, err}
	}()
	select {
	case r := <-done:
		return r.s, r.err
	case <-time.After(10 * time.Second):
		t.Fatal("Process did not finish")
		return pipeline.Stats{}, nil
	}
}

func TestPoolTenFast(t *testing.T) {
	src := &countingSource{items: mkEvents(10), errAt: -1}
	c := &collector{}
	s, err := runPool(t, context.Background(), src, handlerFunc(okHandler), 4, 2, c.emit)
	if err != nil {
		t.Fatalf("err=%v", err)
	}
	if s.Read != 10 || s.Succeeded != 10 || s.Rejected != 0 || s.Failed != 0 {
		t.Fatalf("stats=%+v", s)
	}
	wantOrder(t, c.ids(), 10)
}

func TestPoolStats(t *testing.T) {
	src := &countingSource{items: mkEvents(500), errAt: -1}
	c := &collector{}
	s, err := runPool(t, context.Background(), src, handlerFunc(okHandler), 8, 1, c.emit)
	if err != nil {
		t.Fatalf("err=%v", err)
	}
	if s.Read != 500 || s.Succeeded != 500 {
		t.Fatalf("stats=%+v", s)
	}
	if s.MaxActive < 1 || s.MaxActive > 8 {
		t.Fatalf("MaxActive=%d out of 1..8", s.MaxActive)
	}
	wantOrder(t, c.ids(), 500)
}

func TestPoolBackpressurePermits(t *testing.T) {
	src := &countingSource{items: mkEvents(20), errAt: -1}
	release := make(chan struct{})
	started5 := make(chan struct{})
	var once sync.Once
	h := handlerFunc(func(ctx context.Context, e events.Event) (events.Decision, error) {
		switch e.ID {
		case "e0001":
			select {
			case <-release:
			case <-ctx.Done():
				return events.Decision{}, ctx.Err()
			}
		case "e0005":
			once.Do(func() { close(started5) })
		}
		return okHandler(ctx, e)
	})
	c := &collector{}
	type out struct {
		s   pipeline.Stats
		err error
	}
	done := make(chan out, 1)
	go func() {
		s, err := pipeline.Process(context.Background(), src, h, 3, 2, c.emit)
		done <- out{s, err}
	}()
	select {
	case <-started5:
	case <-time.After(5 * time.Second):
		t.Fatal("index 4 never started")
	}
	if n := atomic.LoadInt64(&src.reads); n != 5 {
		t.Fatalf("reads=%d, want exactly 5 (workers+queue)", n)
	}
	close(release)
	select {
	case r := <-done:
		if r.err != nil {
			t.Fatalf("err=%v", r.err)
		}
		if r.s.Read != 20 || r.s.Succeeded != 20 {
			t.Fatalf("stats=%+v", r.s)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("pool did not resume after release")
	}
	wantOrder(t, c.ids(), 20)
}

func TestPoolSingleWorkerSlow(t *testing.T) {
	src := &countingSource{items: mkEvents(10), errAt: -1}
	release := make(chan struct{})
	started := make(chan struct{})
	var once sync.Once
	h := handlerFunc(func(ctx context.Context, e events.Event) (events.Decision, error) {
		once.Do(func() { close(started) })
		select {
		case <-release:
		case <-ctx.Done():
			return events.Decision{}, ctx.Err()
		}
		return okHandler(ctx, e)
	})
	c := &collector{}
	done := make(chan struct{})
	go func() {
		defer close(done)
		if _, err := pipeline.Process(context.Background(), src, h, 1, 1, c.emit); err != nil {
			t.Errorf("err=%v", err)
		}
	}()
	<-started
	if n := atomic.LoadInt64(&src.reads); n > 2 {
		t.Fatalf("reads=%d, want <=2 for workers=1 queue=1", n)
	}
	close(release)
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("stuck")
	}
}

func TestPoolReverseCompletionKeepsOrder(t *testing.T) {
	src := &countingSource{items: mkEvents(3), errAt: -1}
	release0 := make(chan struct{})
	var others sync.WaitGroup
	others.Add(2)
	go func() { others.Wait(); close(release0) }()
	h := handlerFunc(func(ctx context.Context, e events.Event) (events.Decision, error) {
		if e.ID == "e0001" {
			select {
			case <-release0:
			case <-ctx.Done():
				return events.Decision{}, ctx.Err()
			}
		} else {
			others.Done()
		}
		return okHandler(ctx, e)
	})
	c := &collector{}
	s, err := runPool(t, context.Background(), src, h, 3, 2, c.emit)
	if err != nil {
		t.Fatalf("err=%v", err)
	}
	if s.Succeeded != 3 {
		t.Fatalf("stats=%+v", s)
	}
	wantOrder(t, c.ids(), 3)
}

func TestPoolSinkErrorCancels(t *testing.T) {
	sentinel := errors.New("sink failure")
	src := &countingSource{items: mkEvents(50), errAt: -1}
	var n int
	emit := func(d events.Decision) error {
		n++
		if n == 3 {
			return sentinel
		}
		return nil
	}
	s, err := runPool(t, context.Background(), src, handlerFunc(okHandler), 4, 2, emit)
	if !errors.Is(err, sentinel) {
		t.Fatalf("err=%v want sentinel", err)
	}
	if s.Failed != 1 {
		t.Fatalf("Failed=%d want 1", s.Failed)
	}
	if n > 3 {
		t.Fatalf("emit called %d times after failure", n)
	}
}

func TestPoolRejectedIsNotFailed(t *testing.T) {
	rej := fmt.Errorf("line 3: %w: %w", pipeline.ErrRejected,
		&events.ValidationError{Field: "severity"})
	src := &countingSource{items: mkEvents(5), errAt: 2, err: rej}
	c := &collector{}
	s, err := runPool(t, context.Background(), src, handlerFunc(okHandler), 4, 2, c.emit)
	if !errors.Is(err, pipeline.ErrRejected) {
		t.Fatalf("err=%v", err)
	}
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("cause lost: %v", err)
	}
	if s.Read != 2 || s.Rejected != 1 || s.Failed != 0 {
		t.Fatalf("stats=%+v", s)
	}
}

func TestPoolSourceIOErrorIsFailed(t *testing.T) {
	src := &countingSource{items: mkEvents(5), errAt: 1, err: errors.New("read failure")}
	c := &collector{}
	s, err := runPool(t, context.Background(), src, handlerFunc(okHandler), 4, 2, c.emit)
	if err == nil {
		t.Fatal("want error")
	}
	if s.Read != 1 || s.Rejected != 0 || s.Failed != 1 {
		t.Fatalf("stats=%+v", s)
	}
}

func TestPoolCancelledBeforeStart(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	src := &countingSource{items: mkEvents(10), errAt: -1}
	c := &collector{}
	s, err := runPool(t, ctx, src, handlerFunc(okHandler), 4, 2, c.emit)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err=%v", err)
	}
	if s.Failed != 0 {
		t.Fatalf("Failed=%d", s.Failed)
	}
}

func TestPoolHandlerCancelsRun(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	src := &countingSource{items: mkEvents(200), errAt: -1}
	h := handlerFunc(func(c context.Context, e events.Event) (events.Decision, error) {
		if e.ID == "e0003" {
			cancel()
			return events.Decision{}, context.Canceled
		}
		return okHandler(c, e)
	})
	c := &collector{}
	s, err := runPool(t, ctx, src, h, 4, 2, c.emit)
	if err == nil {
		t.Fatal("want cancellation")
	}
	if s.Failed != 0 {
		t.Fatalf("Failed=%d", s.Failed)
	}
}

func TestPoolNoGoroutineLeak(t *testing.T) {
	before := runtime.NumGoroutine()
	for i := 0; i < 100; i++ {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		src := &countingSource{items: mkEvents(5), errAt: -1}
		c := &collector{}
		if _, err := runPool(t, ctx, src, handlerFunc(okHandler), 4, 2, c.emit); err == nil {
			t.Fatal("want cancellation")
		}
	}
	runtime.Gosched()
	if after := runtime.NumGoroutine(); after > before+8 {
		t.Fatalf("goroutines grew: before=%d after=%d", before, after)
	}
}

func TestPoolInvalidConfig(t *testing.T) {
	src := &countingSource{items: mkEvents(1), errAt: -1}
	c := &collector{}
	for _, tc := range []struct{ w, q int }{{0, 2}, {17, 2}, {4, 0}, {4, 65}} {
		if _, err := pipeline.Process(context.Background(), src, handlerFunc(okHandler),
			tc.w, tc.q, c.emit); !errors.Is(err, pipeline.ErrInvalidPoolConfig) {
			t.Fatalf("w=%d q=%d err=%v", tc.w, tc.q, err)
		}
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
		switch arg {
		case "--input", "--workers", "--queue", "--max-events", "--timeout":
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
import re, pathlib
p = pathlib.Path("internal/cli/run_test.go")
s = p.read_text()
s = s.replace('''	if errOut != "" {
		t.Fatalf("stderr must be empty, got %q", errOut)
	}''', '''	if errOut != "read=2 succeeded=2 rejected=0 failed=0\\n" {
		t.Fatalf("stderr stats expected, got %q", errOut)
	}''')
p.write_text(s)
PY

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab04
bash scripts/check.sh > evidence/lab04/check.txt 2>&1
./bin/au-guard ingest --input testdata/events.jsonl \
  > evidence/lab04/good.jsonl 2> evidence/lab04/good.stats
./bin/au-guard ingest --input testdata/events.jsonl --workers 1 --queue 1 \
  > evidence/lab04/w1q1.jsonl 2> evidence/lab04/w1q1.stats
cat evidence/lab04/good.stats

git add -A
git commit -m "lab04: add bounded event worker pool"
git tag lab04
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab04
fi
echo "ЛР4 готова: тег lab04"