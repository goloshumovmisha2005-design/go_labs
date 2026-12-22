package store

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
)

func tempDBPath(t *testing.T) string {
	t.Helper()
	return filepath.Join(t.TempDir(), "state.db")
}

// TestEventAndAuditRollbackTogether: сбой между INSERT не оставляет
// ни события, ни решения.
func TestEventAndAuditRollbackTogether(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	if _, err := s.db.ExecContext(ctx, `CREATE TRIGGER fail_audit BEFORE INSERT ON audit
		BEGIN SELECT RAISE(ABORT,'fail audit'); END;`); err != nil {
		t.Fatal(err)
	}
	ev := testEvent("evt-rollback")
	if err := s.RecordEvent(ctx, "req", "op", ev, testDecision(ev)); err == nil {
		t.Fatal("trigger must abort the transaction")
	}
	if _, err := s.db.ExecContext(ctx, `DROP TRIGGER fail_audit`); err != nil {
		t.Fatal(err)
	}
	for _, table := range []string{"events", "decisions", "audit"} {
		n, err := s.CountRows(ctx, table)
		if err != nil || n != 0 {
			t.Fatalf("%s=%d err=%v", table, n, err)
		}
	}
	// После удаления триггера та же запись проходит.
	if err := s.RecordEvent(ctx, "req", "op", ev, testDecision(ev)); err != nil {
		t.Fatalf("retry after fixing cause: %v", err)
	}
}

func TestForeignKeyRejectsDecisionWithoutEvent(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	var fk int
	if err := s.db.QueryRowContext(ctx, "PRAGMA foreign_keys").Scan(&fk); err != nil || fk != 1 {
		t.Fatalf("foreign_keys=%d err=%v", fk, err)
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO decisions(event_id,action,reason,created_at) VALUES('ghost','observe','low_severity','now')`)
	if err == nil {
		t.Fatal("decision without event must violate the foreign key")
	}
	if !isConstraint(err) {
		t.Fatalf("want constraint error, got %v", err)
	}
}

func TestSQLPayloadStaysData(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	ev := testEvent("evt-sql-01")
	ev.Severity = 3
	ev.Message = "x ' ); DROP TABLE audit;--"
	d := testDecision(ev)
	if err := s.RecordEvent(ctx, "req", "op", ev, d); err != nil {
		t.Fatal(err)
	}
	n, err := s.CountRows(ctx, "audit")
	if err != nil || n != 1 {
		t.Fatalf("audit table must survive: n=%d err=%v", n, err)
	}
	got, err := s.Decision(ctx, ev.ID)
	if err != nil || got.Action != "observe" {
		t.Fatalf("decision=%+v err=%v", got, err)
	}
}

// TestIdempotencyRejectsChangedPayload и путь отказа apply.
func TestIdempotencyRejectsChangedPayload(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	if _, err := s.db.ExecContext(ctx,
		`CREATE TABLE side_effects(id INTEGER PRIMARY KEY, value TEXT)`); err != nil {
		t.Fatal(err)
	}
	var calls int32
	sentinel := errors.New("apply failed")
	failing := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		if _, err := tx.ExecContext(ctx, `INSERT INTO side_effects(value) VALUES('effect')`); err != nil {
			return nil, err
		}
		return nil, sentinel
	}
	req := ActionRequest{ActorID: "op-1", Key: "key-1", Tool: "mark_reviewed", ArgsHash: hashA}

	if _, err := s.ExecuteAction(ctx, req, failing); !errors.Is(err, sentinel) {
		t.Fatalf("want sentinel, got %v", err)
	}
	var effects int
	if err := s.db.QueryRowContext(ctx, "SELECT COUNT(*) FROM side_effects").Scan(&effects); err != nil {
		t.Fatal(err)
	}
	if effects != 0 {
		t.Fatalf("failed apply left %d effects", effects)
	}
	if n, _ := s.CountRows(ctx, "idempotency_keys"); n != 0 {
		t.Fatalf("failed apply saved %d keys", n)
	}

	working := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		if _, err := tx.ExecContext(ctx, `INSERT INTO side_effects(value) VALUES('effect')`); err != nil {
			return nil, err
		}
		return []byte(`{"ok":true}`), nil
	}
	first, err := s.ExecuteAction(ctx, req, working)
	if err != nil || first.Replayed {
		t.Fatalf("first=%+v err=%v", first, err)
	}
	changed := req
	changed.ArgsHash = hashB
	if _, err := s.ExecuteAction(ctx, changed, working); !errors.Is(err, ErrIdempotencyConflict) {
		t.Fatalf("changed payload=%v", err)
	}
	replay, err := s.ExecuteAction(ctx, req, working)
	if err != nil || !replay.Replayed || string(replay.JSON) != string(first.JSON) {
		t.Fatalf("replay=%+v err=%v", replay, err)
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("apply calls=%d want 2 (one failed, one successful)", got)
	}
}

func TestIdempotencySurvivesReopen(t *testing.T) {
	path := tempDBPath(t)
	ctx := context.Background()
	s, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.db.ExecContext(ctx, `CREATE TABLE side_effects(id INTEGER PRIMARY KEY)`); err != nil {
		t.Fatal(err)
	}
	req := ActionRequest{ActorID: "op-1", Key: "key-restart", Tool: "mark_reviewed", ArgsHash: hashA}
	apply := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		_, err := tx.ExecContext(ctx, `INSERT INTO side_effects DEFAULT VALUES`)
		return []byte(`{"ok":true}`), err
	}
	first, err := s.ExecuteAction(ctx, req, apply)
	if err != nil {
		t.Fatal(err)
	}
	_ = s.Close()

	s2, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s2.Close() })
	var calls int32
	second, err := s2.ExecuteAction(ctx, req, func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		return []byte(`{"ok":false}`), nil
	})
	if err != nil || !second.Replayed || string(second.JSON) != string(first.JSON) {
		t.Fatalf("replay after restart=%+v err=%v", second, err)
	}
	if atomic.LoadInt32(&calls) != 0 {
		t.Fatal("replay must not call apply")
	}
}

func TestConcurrentIdempotencySingleEffect(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	if _, err := s.db.ExecContext(ctx, `CREATE TABLE side_effects(id INTEGER PRIMARY KEY)`); err != nil {
		t.Fatal(err)
	}
	var calls int32
	apply := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		_, err := tx.ExecContext(ctx, `INSERT INTO side_effects DEFAULT VALUES`)
		return []byte(`{"ok":true}`), err
	}
	req := ActionRequest{ActorID: "op-1", Key: "key-race", Tool: "mark_reviewed", ArgsHash: hashA}
	var wg sync.WaitGroup
	errs := make(chan error, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := s.ExecuteAction(ctx, req, apply)
			errs <- err
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatalf("concurrent replay err=%v", err)
		}
	}
	if atomic.LoadInt32(&calls) != 1 {
		t.Fatalf("apply calls=%d", calls)
	}
	var n int
	if err := s.db.QueryRowContext(ctx, "SELECT COUNT(*) FROM side_effects").Scan(&n); err != nil || n != 1 {
		t.Fatalf("effects=%d err=%v", n, err)
	}
}

func TestCountRowsRejectsUnknownTable(t *testing.T) {
	s := openTemp(t)
	if _, err := s.CountRows(context.Background(), "events; DROP TABLE audit"); err == nil {
		t.Fatal("table name must come from an allowlist")
	}
}
