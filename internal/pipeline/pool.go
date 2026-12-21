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
