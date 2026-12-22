package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"example.org/auguard/internal/authn"
)

const hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

func seedEvent(t *testing.T, s *Store, id string) {
	t.Helper()
	ev := testEvent(id)
	if err := s.RecordEvent(context.Background(), "req-seed", "operator-1", ev, testDecision(ev)); err != nil {
		t.Fatal(err)
	}
}

func confirmedApproval(t *testing.T, s *Store, target, hash string) Approval {
	t.Helper()
	a, err := s.CreateApproval(context.Background(), "operator-1", "mark_reviewed", target, hash, 2*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	admin := authn.Principal{ActorID: "admin-2", Role: authn.Administrator}
	if err := s.ConfirmApproval(context.Background(), a.ID, admin); err != nil {
		t.Fatal(err)
	}
	return a
}

func markApply(target, code string) func(context.Context, *sql.Tx) ([]byte, error) {
	return func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		if _, err := tx.ExecContext(ctx,
			`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
			 VALUES(?,?,?,?,?)`,
			"placeholder", target, "operator-1", code, stamp(time.Now()),
		); err != nil {
			return nil, err
		}
		return json.Marshal(map[string]string{"event_id": target, "status": "consumed"})
	}
}

// TestApprovalBindingNegatives меняет ровно один параметр за подтест.
func TestApprovalBindingNegatives(t *testing.T) {
	cases := []struct {
		name  string
		actor string
		tool  string
		key   string
		hash  string
		want  error
	}{
		{"exact_binding", "operator-1", "mark_reviewed", "evt-11", hashA, nil},
		{"changed_actor", "operator-2", "mark_reviewed", "evt-11", hashA, ErrForbidden},
		{"changed_tool", "operator-1", "hash_artifact", "evt-11", hashA, ErrForbidden},
		{"changed_target", "operator-1", "mark_reviewed", "evt-12", hashA, ErrForbidden},
		{"changed_args_hash", "operator-1", "mark_reviewed", "evt-11", hashB, ErrForbidden},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := openTemp(t)
			ctx := context.Background()
			seedEvent(t, s, "evt-11")
			seedEvent(t, s, "evt-12")
			a := confirmedApproval(t, s, "evt-11", hashA)

			req := ActionRequest{
				ActorID: tc.actor, Key: tc.key, Tool: tc.tool,
				ArgsHash: tc.hash, ApprovalID: a.ID,
			}
			_, err := s.ExecuteAction(ctx, req, func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
				_, err := tx.ExecContext(ctx,
					`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
					 VALUES(?,?,?,?,?)`,
					a.ID, tc.key, tc.actor, "investigated", stamp(time.Now()))
				return []byte(`{"ok":true}`), err
			})
			if !errors.Is(err, tc.want) {
				t.Fatalf("err=%v want %v", err, tc.want)
			}
			got, err := s.GetApproval(ctx, a.ID)
			if err != nil {
				t.Fatal(err)
			}
			effects, _ := s.CountRows(ctx, "review_actions")
			if tc.want == nil {
				if got.Status != "consumed" || effects != 1 {
					t.Fatalf("status=%s effects=%d", got.Status, effects)
				}
				return
			}
			if got.Status == "consumed" {
				t.Fatal("denied binding consumed the approval")
			}
			if effects != 0 {
				t.Fatalf("denied binding produced %d effects", effects)
			}
		})
	}
}

// TestIdempotencyKeyIsNotApprovalTarget закрепляет дефект ЛР10:
// ключ идемпотентности выбирает клиент и не равен event_id.
func TestIdempotencyKeyIsNotApprovalTarget(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	seedEvent(t, s, "evt-11")
	a := confirmedApproval(t, s, "evt-11", hashA)

	req := ActionRequest{
		ActorID: "operator-1", Key: "client-operation-key", Tool: "mark_reviewed",
		ArgsHash: hashA, ApprovalID: a.ID,
	}
	res, err := s.ExecuteAction(ctx, req, func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		_, err := tx.ExecContext(ctx,
			`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
			 VALUES(?,?,?,?,?)`, a.ID, "evt-11", "operator-1", "investigated", stamp(time.Now()))
		return []byte(`{"ok":true}`), err
	})
	if err != nil {
		t.Fatalf("distinct idempotency key must work: %v", err)
	}
	if res.Replayed {
		t.Fatal("first call must not be a replay")
	}
	entries, err := s.AuditEntries(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var found bool
	for _, e := range entries {
		if e.Action == "mark_reviewed" && e.TargetID == "evt-11" && e.Outcome == "allowed" {
			found = true
		}
	}
	if !found {
		t.Fatal("audit target must be the approval target, not the idempotency key")
	}
}

// TestApprovalExpiryUsesTimeNotStringOrder закрепляет дефект сравнения
// RFC3339Nano строк: «ровная» секунда не должна выглядеть просроченной.
func TestApprovalExpiryUsesTimeNotStringOrder(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	base := time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)
	s.SetClock(func() time.Time { return base })

	a, err := s.CreateApproval(ctx, "operator-1", "mark_reviewed", "evt-11", hashA, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	// now имеет нулевую дробь, expires_at — нет: строковое сравнение врёт.
	s.SetClock(func() time.Time { return base.Add(30 * time.Second) })
	admin := authn.Principal{ActorID: "admin-2", Role: authn.Administrator}
	if err := s.ConfirmApproval(ctx, a.ID, admin); err != nil {
		t.Fatalf("non-expired approval rejected: %v", err)
	}

	s.SetClock(func() time.Time { return base.Add(2 * time.Minute) })
	b, err := s.CreateApproval(ctx, "operator-1", "mark_reviewed", "evt-11", hashA, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.ConfirmApproval(ctx, b.ID, admin); !errors.Is(err, ErrExpired) {
		t.Fatalf("expired confirm=%v", err)
	}
	got, _ := s.GetApproval(ctx, b.ID)
	if got.Status != "expired" {
		t.Fatalf("status=%s", got.Status)
	}
	// Повторное подтверждение не оживляет заявку.
	if err := s.ConfirmApproval(ctx, b.ID, admin); !errors.Is(err, ErrExpired) {
		t.Fatalf("revived expired approval: %v", err)
	}
}

func TestApprovalSurvivesReopen(t *testing.T) {
	path := tempDBPath(t)
	ctx := context.Background()
	s, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	seedEvent(t, s, "evt-11")
	a := confirmedApproval(t, s, "evt-11", hashA)
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	s2, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s2.Close() })
	got, err := s2.GetApproval(ctx, a.ID)
	if err != nil || got.Status != "confirmed" {
		t.Fatalf("status=%s err=%v", got.Status, err)
	}
}

// TestConcurrentApprovalSingleEffect: два горутины — ровно один эффект.
func TestConcurrentApprovalSingleEffect(t *testing.T) {
	s := openTemp(t)
	ctx := context.Background()
	seedEvent(t, s, "evt-11")
	a := confirmedApproval(t, s, "evt-11", hashA)

	var calls int32
	apply := func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		atomic.AddInt32(&calls, 1)
		_, err := tx.ExecContext(ctx,
			`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
			 VALUES(?,?,?,?,?)`, a.ID, "evt-11", "operator-1", "investigated", stamp(time.Now()))
		return []byte(`{"ok":true}`), err
	}
	var wg sync.WaitGroup
	results := make(chan error, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			req := ActionRequest{
				ActorID: "operator-1", Key: "evt-11", Tool: "mark_reviewed",
				ArgsHash: hashA, ApprovalID: a.ID,
			}
			_, err := s.ExecuteAction(ctx, req, apply)
			results <- err
		}()
	}
	wg.Wait()
	close(results)
	var ok, conflict int
	for err := range results {
		switch {
		case err == nil:
			ok++
		case errors.Is(err, ErrConflict), errors.Is(err, ErrForbidden):
			conflict++
		default:
			t.Fatalf("unexpected err=%v", err)
		}
	}
	if ok != 1 || conflict != 1 {
		t.Fatalf("ok=%d conflict=%d", ok, conflict)
	}
	if atomic.LoadInt32(&calls) != 1 {
		t.Fatalf("apply calls=%d", calls)
	}
	n, _ := s.CountRows(ctx, "review_actions")
	if n != 1 {
		t.Fatalf("effects=%d", n)
	}
}
