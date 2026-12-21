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
