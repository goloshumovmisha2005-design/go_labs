package store

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
)

func openTemp(t *testing.T) *Store {
	t.Helper()
	path := filepath.Join(t.TempDir(), "state.db")
	s, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func testEvent(id string) events.Event {
	return events.Event{ID: id, Kind: "auth", Severity: 2, Message: "m"}
}

func testDecision(ev events.Event) events.Decision {
	return events.Decision{EventID: ev.ID, Action: "observe", Reason: "low_severity"}
}

func TestRecordEventAndDuplicate(t *testing.T) {
	s := openTemp(t)
	ev := testEvent("evt-1")
	if err := s.RecordEvent(context.Background(), "req-1", "op-1", ev, testDecision(ev)); err != nil {
		t.Fatal(err)
	}
	err := s.RecordEvent(context.Background(), "req-2", "op-1", ev, testDecision(ev))
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("duplicate=%v", err)
	}
}

func TestEventAndAuditRollbackTogether(t *testing.T) {
	s := openTemp(t)
	_, err := s.db.Exec(`CREATE TRIGGER fail_audit BEFORE INSERT ON audit
		BEGIN SELECT RAISE(ABORT,'fail audit'); END;`)
	if err != nil {
		t.Fatal(err)
	}
	ev := testEvent("evt-rollback")
	if err := s.RecordEvent(context.Background(), "req", "op", ev, testDecision(ev)); err == nil {
		t.Fatal("want trigger failure")
	}
	_, _ = s.db.Exec(`DROP TRIGGER fail_audit`)
	for _, table := range []string{"events", "decisions", "audit"} {
		var n int
		if err := s.db.QueryRow("SELECT COUNT(*) FROM " + table).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n != 0 {
			t.Fatalf("%s count=%d", table, n)
		}
	}
}

func TestApprovalDurableAcrossReopen(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.db")
	ctx := context.Background()
	s, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	a, err := s.CreateApproval(ctx, "op-1", "mark_reviewed", "evt-1", "hash", time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	admin := authn.Principal{ActorID: "admin-1", Role: authn.Administrator}
	if err := s.ConfirmApproval(ctx, a.ID, admin); err != nil {
		t.Fatal(err)
	}
	_ = s.Close()

	s2, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer s2.Close()
	got, err := s2.GetApproval(ctx, a.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.Status != "confirmed" || got.ConfirmerID != "admin-1" {
		t.Fatalf("approval=%+v", got)
	}
}

func TestIdempotencyReplayAndConflict(t *testing.T) {
	s := openTemp(t)
	_, err := s.db.Exec(`CREATE TABLE side_effects(id INTEGER PRIMARY KEY, value TEXT)`)
	if err != nil {
		t.Fatal(err)
	}
	var calls int32
	apply := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		if _, err := tx.ExecContext(ctx, `INSERT INTO side_effects(value) VALUES('effect')`); err != nil {
			return nil, err
		}
		return []byte(`{"ok":true}`), nil
	}
	req := ActionRequest{ActorID: "op-1", Key: "key-1", Tool: "mark_reviewed", ArgsHash: "hash-A"}
	first, err := s.ExecuteAction(context.Background(), req, apply)
	if err != nil || first.Replayed {
		t.Fatalf("first=%+v err=%v", first, err)
	}
	second, err := s.ExecuteAction(context.Background(), req, apply)
	if err != nil || !second.Replayed || string(second.JSON) != string(first.JSON) {
		t.Fatalf("second=%+v err=%v", second, err)
	}
	if atomic.LoadInt32(&calls) != 1 {
		t.Fatalf("calls=%d", calls)
	}
	req.ArgsHash = "hash-B"
	if _, err := s.ExecuteAction(context.Background(), req, apply); !errors.Is(err, ErrIdempotencyConflict) {
		t.Fatalf("changed hash=%v", err)
	}
}

func TestConcurrentIdempotencyOneEffect(t *testing.T) {
	s := openTemp(t)
	_, err := s.db.Exec(`CREATE TABLE side_effects(id INTEGER PRIMARY KEY, value TEXT)`)
	if err != nil {
		t.Fatal(err)
	}
	var calls int32
	apply := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		_, err := tx.ExecContext(ctx, `INSERT INTO side_effects(value) VALUES('effect')`)
		return []byte(`{"ok":true}`), err
	}
	req := ActionRequest{ActorID: "op-1", Key: "key-concurrent", Tool: "mark_reviewed", ArgsHash: "hash-A"}
	var wg sync.WaitGroup
	errs := make(chan error, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := s.ExecuteAction(context.Background(), req, apply)
			errs <- err
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if atomic.LoadInt32(&calls) != 1 {
		t.Fatalf("calls=%d", calls)
	}
}
