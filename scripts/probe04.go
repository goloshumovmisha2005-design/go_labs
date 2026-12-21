package main

import (
	"context"
	"fmt"
	"io"
	"sync/atomic"
	"time"

	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

type probeSource struct {
	total       int
	calls       int64
	rejectAfter int
}

func (s *probeSource) Next(ctx context.Context) (events.Event, error) {
	if err := ctx.Err(); err != nil {
		return events.Event{}, err
	}
	i := int(atomic.AddInt64(&s.calls, 1)) - 1
	if s.rejectAfter >= 0 && i >= s.rejectAfter {
		return events.Event{}, fmt.Errorf("line %d: %w: %w", i+1, pipeline.ErrRejected, events.ErrInvalidEvent)
	}
	if i >= s.total {
		return events.Event{}, io.EOF
	}
	return events.Event{ID: fmt.Sprintf("e%d", i), Kind: "auth", Severity: 2, Message: "m"}, nil
}

type hFunc func(context.Context, events.Event) (events.Decision, error)

func (f hFunc) Handle(ctx context.Context, e events.Event) (events.Decision, error) {
	return f(ctx, e)
}

func ok(e events.Event) events.Decision {
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "low_severity"}
}

func main() {
	cfg := config.Default()
	fmt.Printf("workers_default=%d queue_default=%d\n", cfg.Workers, cfg.Queue)

	release := make(chan struct{})
	blocked := make(chan struct{})
	src := &probeSource{total: 20, rejectAfter: -1}
	h := hFunc(func(ctx context.Context, e events.Event) (events.Decision, error) {
		if e.ID == "e0" {
			close(blocked)
			select {
			case <-release:
			case <-ctx.Done():
				return events.Decision{}, ctx.Err()
			}
		}
		return ok(e), nil
	})
	done := make(chan struct{})
	var stats pipeline.Stats
	var perr error
	go func() {
		stats, perr = pipeline.Process(context.Background(), src, h, 3, 2, func(events.Decision) error { return nil })
		close(done)
	}()
	<-blocked
	time.Sleep(300 * time.Millisecond)
	inflight := atomic.LoadInt64(&src.calls)
	close(release)
	<-done
	fmt.Printf("backpressure_next_calls=%d succeeded=%d err=%v\n", inflight, stats.Succeeded, perr)

	src2 := &probeSource{total: 50, rejectAfter: -1}
	h2 := hFunc(func(ctx context.Context, e events.Event) (events.Decision, error) {
		time.Sleep(time.Millisecond)
		return ok(e), nil
	})
	st2, err2 := pipeline.Process(context.Background(), src2, h2, cfg.Workers, cfg.Queue, func(events.Decision) error { return nil })
	fmt.Printf("max_active=%d read=%d succeeded=%d err=%v\n", st2.MaxActive, st2.Read, st2.Succeeded, err2)

	src3 := &probeSource{total: 2, rejectAfter: 2}
	st3, err3 := pipeline.Process(context.Background(), src3, h2, cfg.Workers, cfg.Queue, func(events.Decision) error { return nil })
	fmt.Printf("rejected_read=%d rejected_succeeded=%d rejected=%d failed=%d err=%v\n",
		st3.Read, st3.Succeeded, st3.Rejected, st3.Failed, err3)
}
