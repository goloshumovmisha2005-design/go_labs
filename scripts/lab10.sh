#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/authn/authn.go ] || { echo "Сначала ЛР9"; exit 1; }
command -v gcc >/dev/null || { echo "Нужен gcc для SQLite/race"; exit 1; }

mkdir -p internal/store/migrations evidence/lab10 var

# Единственная новая зависимость курса на этом этапе.
GOPROXY=https://proxy.golang.org,direct go get github.com/mattn/go-sqlite3@v1.14.49

# Старое in-memory approval больше не используется HTTP/CLI.
rm -f internal/authn/approval.go internal/authn/approval_test.go

cat > internal/store/migrations/001_core.sql <<'EOF'
CREATE TABLE events(
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK(kind IN('auth','file','process')),
  severity INTEGER NOT NULL CHECK(severity BETWEEN 0 AND 10),
  message TEXT NOT NULL CHECK(length(CAST(message AS BLOB)) <= 4096),
  artifact TEXT,
  created_at TEXT NOT NULL
);

CREATE TABLE decisions(
  event_id TEXT PRIMARY KEY REFERENCES events(id),
  action TEXT NOT NULL CHECK(action IN('observe','review')),
  reason TEXT NOT NULL CHECK(reason IN('low_severity','high_severity')),
  created_at TEXT NOT NULL
);

CREATE TABLE audit(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  request_id TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  action TEXT NOT NULL,
  target_id TEXT NOT NULL,
  outcome TEXT NOT NULL,
  details_hash TEXT NOT NULL,
  created_at TEXT NOT NULL
);
EOF

cat > internal/store/migrations/002_controls.sql <<'EOF'
CREATE TABLE approvals(
  id TEXT PRIMARY KEY,
  actor_id TEXT NOT NULL,
  confirmer_id TEXT,
  tool_name TEXT NOT NULL,
  target_id TEXT NOT NULL,
  args_hash TEXT NOT NULL CHECK(length(args_hash) > 0),
  status TEXT NOT NULL CHECK(status IN('pending','confirmed','consumed','expired','cancelled')),
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  confirmed_at TEXT,
  consumed_at TEXT
);

CREATE TABLE idempotency_keys(
  actor_id TEXT NOT NULL,
  key TEXT NOT NULL,
  tool_name TEXT NOT NULL,
  args_hash TEXT NOT NULL CHECK(length(args_hash) > 0),
  state TEXT NOT NULL CHECK(state IN('complete')),
  result_json TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY(actor_id,key)
);

CREATE INDEX audit_created_idx ON audit(created_at);
CREATE INDEX approvals_status_expiry_idx ON approvals(status,expires_at);

CREATE TABLE review_actions(
  approval_id TEXT PRIMARY KEY REFERENCES approvals(id),
  event_id TEXT NOT NULL REFERENCES events(id),
  actor_id TEXT NOT NULL,
  resolution_code TEXT NOT NULL CHECK(resolution_code IN('investigated','false_positive','follow_up')),
  created_at TEXT NOT NULL
);
EOF

cat > internal/store/store.go <<'EOF'
package store

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"time"

	sqlite3 "github.com/mattn/go-sqlite3"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
)

//go:embed migrations/*.sql
var migrationsFS embed.FS

var (
	ErrConflict            = errors.New("conflict")
	ErrNotFound            = errors.New("not found")
	ErrExpired             = errors.New("expired")
	ErrForbidden           = errors.New("forbidden")
	ErrIdempotencyConflict = errors.New("idempotency conflict")
)

type Store struct {
	db   *sql.DB
	path string
}

type Approval struct {
	ID          string
	ActorID     string
	ConfirmerID string
	Tool        string
	TargetID    string
	ArgsHash    string
	Status      string
	CreatedAt   time.Time
	ExpiresAt   time.Time
	ConfirmedAt time.Time
	ConsumedAt  time.Time
}

type ActionRequest struct {
	ActorID    string
	Key        string
	Tool       string
	TargetID   string
	ArgsHash   string
	ApprovalID string
}

type ActionResult struct {
	JSON     []byte
	Replayed bool
}

func Open(ctx context.Context, path string) (*Store, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create db dir: %w", err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return nil, fmt.Errorf("chmod db dir: %w", err)
	}
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
		if err != nil {
			return nil, fmt.Errorf("create db file: %w", err)
		}
		_ = f.Close()
	} else if err == nil {
		_ = os.Chmod(path, 0o600)
	}

	u := url.URL{
		Scheme:   "file",
		Path:     path,
		RawQuery: "_foreign_keys=on&_busy_timeout=5000",
	}
	db, err := sql.Open("sqlite3", u.String())
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("ping sqlite: %w", err)
	}
	s := &Store{db: db, path: path}
	if err := s.migrate(ctx); err != nil {
		_ = db.Close()
		return nil, err
	}
	var fk int
	if err := db.QueryRowContext(ctx, "PRAGMA foreign_keys").Scan(&fk); err != nil || fk != 1 {
		_ = db.Close()
		return nil, errors.New("foreign_keys not enabled")
	}
	return s, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) Ping(ctx context.Context) error { return s.db.PingContext(ctx) }

func (s *Store) migrate(ctx context.Context) error {
	_, err := s.db.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations(
		version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL
	)`)
	if err != nil {
		return fmt.Errorf("create schema_migrations: %w", err)
	}
	migrations := []struct {
		version int
		name    string
	}{
		{1, "migrations/001_core.sql"},
		{2, "migrations/002_controls.sql"},
	}
	for _, m := range migrations {
		var count int
		if err := s.db.QueryRowContext(ctx,
			"SELECT COUNT(*) FROM schema_migrations WHERE version=?", m.version,
		).Scan(&count); err != nil {
			return err
		}
		if count > 0 {
			continue
		}
		raw, err := migrationsFS.ReadFile(m.name)
		if err != nil {
			return err
		}
		tx, err := s.db.BeginTx(ctx, nil)
		if err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, string(raw)); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("apply migration %d: %w", m.version, err)
		}
		if _, err := tx.ExecContext(ctx,
			"INSERT INTO schema_migrations(version,applied_at) VALUES(?,?)",
			m.version, time.Now().UTC().Format(time.RFC3339Nano),
		); err != nil {
			_ = tx.Rollback()
			return err
		}
		if err := tx.Commit(); err != nil {
			return err
		}
	}
	return nil
}

func isConstraint(err error) bool {
	var se sqlite3.Error
	return errors.As(err, &se) && se.Code == sqlite3.ErrConstraint
}

func (s *Store) RecordEvent(
	ctx context.Context, requestID, actorID string,
	ev events.Event, d events.Decision,
) error {
	if err := ev.Validate(); err != nil {
		return fmt.Errorf("validate event: %w", err)
	}
	if d.EventID != ev.ID {
		return errors.New("decision event mismatch")
	}
	wantAction, wantReason := "review", "high_severity"
	if ev.Severity < 7 {
		wantAction, wantReason = "observe", "low_severity"
	}
	if d.Action != wantAction || d.Reason != wantReason {
		return errors.New("decision does not match policy")
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()

	if _, err := tx.ExecContext(ctx,
		`INSERT INTO events(id,kind,severity,message,artifact,created_at)
		 VALUES(?,?,?,?,?,?)`,
		ev.ID, ev.Kind, ev.Severity, ev.Message, ev.Artifact, now,
	); err != nil {
		if isConstraint(err) {
			return ErrConflict
		}
		return fmt.Errorf("insert event: %w", err)
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO decisions(event_id,action,reason,created_at) VALUES(?,?,?,?)`,
		d.EventID, d.Action, d.Reason, now,
	); err != nil {
		return fmt.Errorf("insert decision: %w", err)
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO audit(request_id,actor_id,action,target_id,outcome,details_hash,created_at)
		 VALUES(?,?,?,?,?,?,?)`,
		requestID, actorID, "ingest", ev.ID, "allowed", "", now,
	); err != nil {
		return fmt.Errorf("insert audit: %w", err)
	}
	return tx.Commit()
}

func (s *Store) EventExists(ctx context.Context, id string) (bool, error) {
	var n int
	err := s.db.QueryRowContext(ctx, "SELECT COUNT(*) FROM events WHERE id=?", id).Scan(&n)
	return n > 0, err
}

func (s *Store) Decision(ctx context.Context, eventID string) (events.Decision, error) {
	var d events.Decision
	err := s.db.QueryRowContext(ctx,
		"SELECT event_id,action,reason FROM decisions WHERE event_id=?", eventID,
	).Scan(&d.EventID, &d.Action, &d.Reason)
	if errors.Is(err, sql.ErrNoRows) {
		return events.Decision{}, ErrNotFound
	}
	return d, err
}

func (s *Store) CreateApproval(
	ctx context.Context, actorID, tool, targetID, argsHash string, ttl time.Duration,
) (Approval, error) {
	now := time.Now().UTC()
	a := Approval{
		ID:        newID(),
		ActorID:   actorID,
		Tool:      tool,
		TargetID:  targetID,
		ArgsHash:  argsHash,
		Status:    "pending",
		CreatedAt: now,
		ExpiresAt: now.Add(ttl),
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO approvals(id,actor_id,tool_name,target_id,args_hash,status,created_at,expires_at)
		 VALUES(?,?,?,?,?,?,?,?)`,
		a.ID, a.ActorID, a.Tool, a.TargetID, a.ArgsHash, a.Status,
		a.CreatedAt.Format(time.RFC3339Nano), a.ExpiresAt.Format(time.RFC3339Nano),
	)
	if err != nil {
		return Approval{}, err
	}
	return a, nil
}

type rowQueryer interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func (s *Store) GetApproval(ctx context.Context, id string) (Approval, error) {
	return s.getApproval(ctx, s.db, id)
}

func (s *Store) getApproval(ctx context.Context, q rowQueryer, id string) (Approval, error) {
	var a Approval
	var created, expires string
	var confirmer, confirmed, consumed sql.NullString
	err := q.QueryRowContext(ctx,
		`SELECT id,actor_id,confirmer_id,tool_name,target_id,args_hash,status,
		        created_at,expires_at,confirmed_at,consumed_at
		 FROM approvals WHERE id=?`, id,
	).Scan(&a.ID, &a.ActorID, &confirmer, &a.Tool, &a.TargetID, &a.ArgsHash,
		&a.Status, &created, &expires, &confirmed, &consumed)
	if errors.Is(err, sql.ErrNoRows) {
		return Approval{}, ErrNotFound
	}
	if err != nil {
		return Approval{}, err
	}
	a.ConfirmerID = confirmer.String
	a.CreatedAt, _ = time.Parse(time.RFC3339Nano, created)
	a.ExpiresAt, _ = time.Parse(time.RFC3339Nano, expires)
	if confirmed.Valid {
		a.ConfirmedAt, _ = time.Parse(time.RFC3339Nano, confirmed.String)
	}
	if consumed.Valid {
		a.ConsumedAt, _ = time.Parse(time.RFC3339Nano, consumed.String)
	}
	return a, nil
}

func (s *Store) ConfirmApproval(ctx context.Context, id string, confirmer authn.Principal) error {
	if confirmer.Role != authn.Administrator {
		return ErrForbidden
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	res, err := s.db.ExecContext(ctx,
		`UPDATE approvals SET status='confirmed', confirmer_id=?, confirmed_at=?
		 WHERE id=? AND actor_id<>? AND status='pending' AND expires_at>?`,
		confirmer.ActorID, now, id, confirmer.ActorID, now,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 1 {
		return nil
	}
	return s.approvalFailure(ctx, id, confirmer.ActorID)
}

func (s *Store) approvalFailure(ctx context.Context, id, actorID string) error {
	a, err := s.GetApproval(ctx, id)
	if err != nil {
		return err
	}
	if a.ActorID == actorID {
		return ErrForbidden
	}
	if a.Status == "expired" || !time.Now().UTC().Before(a.ExpiresAt) {
		_, _ = s.db.ExecContext(ctx, "UPDATE approvals SET status='expired' WHERE id=?", id)
		return ErrExpired
	}
	if a.Status != "pending" && a.Status != "confirmed" {
		return ErrConflict
	}
	return ErrConflict
}

func (s *Store) consumeApprovalTx(
	ctx context.Context, tx *sql.Tx,
	id string, actor authn.Principal, tool, targetID, argsHash string,
) error {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	res, err := tx.ExecContext(ctx,
		`UPDATE approvals SET status='consumed', consumed_at=?
		 WHERE id=? AND actor_id=? AND tool_name=? AND target_id=? AND args_hash=?
		   AND status='confirmed' AND expires_at>?`,
		now, id, actor.ActorID, tool, targetID, argsHash, now,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 1 {
		return nil
	}
	a, err := s.getApproval(ctx, tx, id)
	if err != nil {
		return err
	}
	if a.ActorID != actor.ActorID || a.Tool != tool || a.TargetID != targetID || a.ArgsHash != argsHash {
		return ErrForbidden
	}
	if a.Status == "expired" || !time.Now().UTC().Before(a.ExpiresAt) {
		return ErrExpired
	}
	if a.Status == "consumed" {
		return ErrConflict
	}
	return ErrForbidden
}

func (s *Store) ConsumeApproval(
	ctx context.Context, id string, actor authn.Principal, tool, targetID, argsHash string,
) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.consumeApprovalTx(ctx, tx, id, actor, tool, targetID, argsHash); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) ExecuteAction(
	ctx context.Context, req ActionRequest,
	apply func(context.Context, *sql.Tx) ([]byte, error),
) (ActionResult, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ActionResult{}, err
	}
	defer tx.Rollback()

	var tool, hash, result string
	err = tx.QueryRowContext(ctx,
		"SELECT tool_name,args_hash,result_json FROM idempotency_keys WHERE actor_id=? AND key=?",
		req.ActorID, req.Key,
	).Scan(&tool, &hash, &result)
	if err == nil {
		if tool != req.Tool || hash != req.ArgsHash {
			return ActionResult{}, ErrIdempotencyConflict
		}
		return ActionResult{JSON: []byte(result), Replayed: true}, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return ActionResult{}, err
	}

	if req.ApprovalID != "" {
		actor := authn.Principal{ActorID: req.ActorID, Role: authn.Operator}
		if err := s.consumeApprovalTx(ctx, tx, req.ApprovalID, actor, req.Tool, req.TargetID, req.ArgsHash); err != nil {
			return ActionResult{}, err
		}
	}
	raw, err := apply(ctx, tx)
	if err != nil {
		return ActionResult{}, err
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	auditTarget := req.Key
	if req.TargetID != "" {
		auditTarget = req.TargetID
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO audit(request_id,actor_id,action,target_id,outcome,details_hash,created_at)
		 VALUES(?,?,?,?,?,?,?)`,
		newID(), req.ActorID, req.Tool, auditTarget, "allowed", req.ArgsHash, now,
	); err != nil {
		return ActionResult{}, err
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO idempotency_keys(actor_id,key,tool_name,args_hash,state,result_json,created_at)
		 VALUES(?,?,?,?, 'complete', ?, ?)`,
		req.ActorID, req.Key, req.Tool, req.ArgsHash, string(raw), now,
	); err != nil {
		if isConstraint(err) {
			_ = tx.Rollback()
			var t2, h2, r2 string
			e2 := s.db.QueryRowContext(ctx,
				"SELECT tool_name,args_hash,result_json FROM idempotency_keys WHERE actor_id=? AND key=?",
				req.ActorID, req.Key,
			).Scan(&t2, &h2, &r2)
			if e2 == nil && t2 == req.Tool && h2 == req.ArgsHash {
				return ActionResult{JSON: []byte(r2), Replayed: true}, nil
			}
			return ActionResult{}, ErrIdempotencyConflict
		}
		return ActionResult{}, err
	}
	if err := tx.Commit(); err != nil {
		return ActionResult{}, err
	}
	return ActionResult{JSON: raw, Replayed: false}, nil
}

func newID() string {
	raw := make([]byte, 16)
	if _, err := readRand(raw); err != nil {
		return "00000000000000000000000000000000"
	}
	return hexEncode(raw)
}
EOF

cat > internal/store/rand.go <<'EOF'
package store

import (
	"crypto/rand"
	"encoding/hex"
)

func readRand(b []byte) (int, error) { return rand.Read(b) }
func hexEncode(b []byte) string     { return hex.EncodeToString(b) }
EOF

cat > internal/store/store_test.go <<'EOF'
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
EOF

cat > internal/httpapi/server.go <<'EOF'
package httpapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/policy"
	"example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

const (
	MaxHeaderBytes  = 16 << 10
	RequestIDHeader = "X-Au-Guard-Request-Id"
)

type requestIDKey struct{}

type Ingestor interface {
	Ingest(context.Context, events.Event) (events.Decision, error)
}

type Readiness interface {
	Ping(context.Context) error
}

type Deps struct {
	Records   []authn.TokenRecord
	Artifacts *tools.ArtifactReader
	Hasher    *tools.HashArtifact
	Store     *store.Store
}

type Server struct {
	ingestor  Ingestor
	readiness Readiness
	deps      Deps
}

func NewServer(ingestor Ingestor, readiness Readiness, deps Deps) *Server {
	return &Server{ingestor: ingestor, readiness: readiness, deps: deps}
}

func RequestIDFromContext(ctx context.Context) string {
	id, _ := ctx.Value(requestIDKey{}).(string)
	return id
}

func (s *Server) Handler() http.Handler {
	protected := authn.Middleware(s.deps.Records, http.HandlerFunc(s.protectedRoute))
	return withRequestID(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		switch {
		case path == "/healthz":
			if r.Method != http.MethodGet {
				methodNotAllowed(w, http.MethodGet)
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("ok"))
		case path == "/readyz":
			if r.Method != http.MethodGet {
				methodNotAllowed(w, http.MethodGet)
				return
			}
			s.handleReady(w, r)
		case isProtectedPath(path):
			protected.ServeHTTP(w, r)
		default:
			writeError(w, http.StatusNotFound, "not found")
		}
	}))
}

func isProtectedPath(path string) bool {
	switch path {
	case "/v1/events", "/v1/tools/read_artifact", "/v1/tools/hash_artifact",
		"/v1/approvals", "/v1/tools/mark_reviewed":
		return true
	}
	return strings.HasPrefix(path, "/v1/approvals/") && strings.HasSuffix(path, "/confirm")
}

func (s *Server) handleReady(w http.ResponseWriter, r *http.Request) {
	if s.readiness == nil {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 500*time.Millisecond)
	defer cancel()
	if err := s.readiness.Ping(ctx); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "not_ready"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

func (s *Server) protectedRoute(w http.ResponseWriter, r *http.Request) {
	p, ok := authn.FromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthenticated")
		return
	}
	path := r.URL.Path
	switch {
	case path == "/v1/events":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleEvents(w, r, p)
	case path == "/v1/tools/read_artifact":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleReadArtifact(w, r, p)
	case path == "/v1/tools/hash_artifact":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleHashArtifact(w, r, p)
	case path == "/v1/approvals":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleCreateApproval(w, r, p)
	case path == "/v1/tools/mark_reviewed":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleMarkReviewed(w, r, p)
	case strings.HasPrefix(path, "/v1/approvals/") && strings.HasSuffix(path, "/confirm"):
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleConfirmApproval(w, r, p)
	default:
		writeError(w, http.StatusNotFound, "not found")
	}
}

func (s *Server) readBody(r *http.Request) ([]byte, error) {
	if r.Body == nil {
		return nil, errEmptyBody
	}
	return io.ReadAll(io.LimitReader(r.Body, MaxBodyBytes+1))
}

func decodeJSON(raw []byte, dst any, max int64) error {
	if int64(len(raw)) > max {
		return errBodyTooLarge
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("%w: %v", errBadJSON, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return errTrailing
	}
	return nil
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanIngest(p) {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	event, err := decodeEvent(body, MaxBodyBytes)
	if err != nil {
		switch {
		case errors.Is(err, errBodyTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, "body too large")
		case errors.Is(err, events.ErrInvalidEvent):
			writeError(w, http.StatusUnprocessableEntity, "invalid event")
		default:
			writeError(w, http.StatusBadRequest, "invalid request body")
		}
		return
	}
	decision, err := s.ingestor.Ingest(r.Context(), event)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "processing failed")
		return
	}
	requestID := RequestIDFromContext(r.Context())
	if err := s.deps.Store.RecordEvent(r.Context(), requestID, p.ActorID, event, decision); err != nil {
		if errors.Is(err, store.ErrConflict) {
			writeError(w, http.StatusConflict, "event already exists")
			return
		}
		writeError(w, http.StatusInternalServerError, "storage failed")
		return
	}
	writeJSON(w, http.StatusOK, decision)
}

type pathArgs struct {
	Path string `json:"path"`
}

func (s *Server) handleReadArtifact(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanInvoke(p, policy.ReadArtifact) {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Artifacts == nil {
		writeError(w, http.StatusServiceUnavailable, "artifacts unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args pathArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	data, err := s.deps.Artifacts.Read(r.Context(), args.Path)
	if err != nil {
		writeError(w, http.StatusUnprocessableEntity, "artifact rejected")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"path":    args.Path,
		"bytes":   len(data),
		"content": string(data),
	})
}

func (s *Server) handleHashArtifact(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanInvoke(p, policy.HashArtifact) {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Hasher == nil {
		writeError(w, http.StatusServiceUnavailable, "hash unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args pathArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	res, err := s.deps.Hasher.Run(r.Context(), args.Path)
	if err != nil {
		writeError(w, http.StatusUnprocessableEntity, "hash rejected")
		return
	}
	writeJSON(w, http.StatusOK, res)
}

type createApprovalArgs struct {
	Tool      string          `json:"tool"`
	Arguments json.RawMessage `json:"arguments"`
}

func (s *Server) handleCreateApproval(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args createApprovalArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	if args.Tool != string(policy.MarkReviewed) {
		writeError(w, http.StatusUnprocessableEntity, "unsupported tool")
		return
	}
	if !policy.CanRequestApproval(p, policy.MarkReviewed) {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	markArgs, err := tools.DecodeMarkReviewedArgs(args.Arguments)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid mark arguments")
		return
	}
	hash, err := tools.CanonicalMarkHash(markArgs)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "hash failed")
		return
	}
	approval, err := s.deps.Store.CreateApproval(r.Context(), p.ActorID, args.Tool, markArgs.EventID, hash, 2*time.Minute)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "approval failed")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"id":         approval.ID,
		"actor_id":   approval.ActorID,
		"tool":       approval.Tool,
		"args_hash":  approval.ArgsHash,
		"expires_at": approval.ExpiresAt.UTC().Format(time.RFC3339Nano),
	})
}

func (s *Server) handleConfirmApproval(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanConfirm(p) {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
		return
	}
	id := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/v1/approvals/"), "/confirm")
	if id == "" || strings.Contains(id, "/") {
		writeError(w, http.StatusNotFound, "not found")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	if len(body) == 0 {
		body = []byte("{}")
	}
	var empty struct{}
	if err := decodeJSON(body, &empty, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid body")
		return
	}
	if err := s.deps.Store.ConfirmApproval(r.Context(), id, p); err != nil {
		writeError(w, storeStatus(err), "approval rejected")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"id": id, "status": "confirmed"})
}

type markReviewedArgs struct {
	ApprovalID string          `json:"approval_id"`
	Arguments  json.RawMessage `json:"arguments"`
}

func (s *Server) handleMarkReviewed(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if p.Role != authn.Operator {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args markReviewedArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	markArgs, err := tools.DecodeMarkReviewedArgs(args.Arguments)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid mark arguments")
		return
	}
	exists, err := s.deps.Store.EventExists(r.Context(), markArgs.EventID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "storage failed")
		return
	}
	if !exists {
		writeError(w, http.StatusUnprocessableEntity, "event not found")
		return
	}
	hash, err := tools.CanonicalMarkHash(markArgs)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "hash failed")
		return
	}
	key := r.Header.Get("Idempotency-Key")
	if key == "" {
		key = newID()
	}
	req := store.ActionRequest{
		ActorID:    p.ActorID,
		Key:        key,
		Tool:       string(policy.MarkReviewed),
		TargetID:   markArgs.EventID,
		ArgsHash:   hash,
		ApprovalID: args.ApprovalID,
	}
	result, err := s.deps.Store.ExecuteAction(r.Context(), req, func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		_, err := tx.ExecContext(ctx,
			`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
			 VALUES(?,?,?,?,?)`,
			args.ApprovalID, markArgs.EventID, p.ActorID, markArgs.ResolutionCode,
			time.Now().UTC().Format(time.RFC3339Nano),
		)
		if err != nil {
			return nil, err
		}
		return json.Marshal(map[string]string{
			"event_id":        markArgs.EventID,
			"actor_id":        p.ActorID,
			"resolution_code": markArgs.ResolutionCode,
			"approval_id":     args.ApprovalID,
			"status":          "consumed",
		})
	})
	if err != nil {
		writeError(w, storeStatus(err), "approval rejected")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if result.Replayed {
		w.Header().Set("Idempotency-Replayed", "true")
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(result.JSON)
}

func storeStatus(err error) int {
	switch {
	case errors.Is(err, store.ErrNotFound):
		return http.StatusNotFound
	case errors.Is(err, store.ErrExpired):
		return http.StatusGone
	case errors.Is(err, store.ErrConflict), errors.Is(err, store.ErrIdempotencyConflict):
		return http.StatusConflict
	case errors.Is(err, store.ErrForbidden):
		return http.StatusForbidden
	default:
		return http.StatusInternalServerError
	}
}

func withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newID()
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func newID() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return hex.EncodeToString(make([]byte, 16))
	}
	return hex.EncodeToString(raw)
}

func methodNotAllowed(w http.ResponseWriter, allowed string) {
	w.Header().Set("Allow", allowed)
	writeError(w, http.StatusMethodNotAllowed, "method not allowed")
}

func writeError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": msg})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
EOF

# server.go uses database/sql in the mark_reviewed callback.
python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/httpapi/server.go")
s = p.read_text()
s = s.replace('\t"crypto/rand"\n', '\t"crypto/rand"\n\t"database/sql"\n', 1)
p.write_text(s)
PY

cat > internal/cli/run.go <<'EOF'
package cli

import (
	"strings"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/pipeline"
	"example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

func Run(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 {
		usage(errOut)
		return 2
	}
	switch args[0] {
	case "ingest":
		return runIngest(ctx, args[1:], in, out, errOut)
	case "serve":
		return runServe(ctx, args[1:], errOut)
	case "token":
		return runToken(args[1:], out, errOut)
	default:
		usage(errOut)
		return 2
	}
}

func usage(errOut io.Writer) {
	fmt.Fprintln(errOut, "usage: au-guard ingest [--input -|FILE] [--workers N] [--queue N] [--max-events N] [--timeout D] [--hash-timeout D]")
	fmt.Fprintln(errOut, "usage: au-guard serve [--addr 127.0.0.1:PORT] --tokens-file PATH [--artifact-root DIR] [--db PATH]")
	fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
}

func runIngest(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	cfg := config.Default()
	input := "-"
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch arg {
		case "--input", "--workers", "--queue", "--max-events", "--timeout", "--hash-timeout":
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
		case "--hash-timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid hash timeout")
				return 2
			}
			cfg.HashTimeout = d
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

type ruleIngestor struct{}

func (ruleIngestor) Ingest(ctx context.Context, e events.Event) (events.Decision, error) {
	return pipeline.RuleHandler{}.Handle(ctx, e)
}

func runServe(ctx context.Context, args []string, errOut io.Writer) int {
	addr := "127.0.0.1:8080"
	tokensFile := ""
	artifactRoot := "var/artifacts"
	dbPath := "var/state.db"
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--addr", "--tokens-file", "--artifact-root", "--db":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", args[i])
			return 2
		}
		i++
		switch args[i-1] {
		case "--addr":
			addr = args[i]
		case "--tokens-file":
			tokensFile = args[i]
		case "--artifact-root":
			artifactRoot = args[i]
		case "--db":
			dbPath = args[i]
		}
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" {
		fmt.Fprintln(errOut, "serve addr must be 127.0.0.1:PORT")
		return 2
	}
	if tokensFile == "" {
		fmt.Fprintln(errOut, "serve requires --tokens-file")
		return 2
	}
	cfg := config.Default()
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	wd, err := os.Getwd()
	if err != nil {
		fmt.Fprintln(errOut, "cannot determine checkout root")
		return 4
	}
	records, err := authn.LoadTokens(tokensFile, wd)
	if err != nil {
		fmt.Fprintln(errOut, "tokens configuration rejected")
		return 4
	}
	artifacts, err := tools.NewArtifactReader(artifactRoot, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(errOut, "artifact root unavailable")
		return 4
	}
	defer artifacts.Close()
	hasher, err := tools.NewHashArtifact(artifacts, cfg.HashTimeout)
	if err != nil {
		fmt.Fprintln(errOut, "hash configuration invalid")
		return 2
	}
	openCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	st, err := store.Open(openCtx, dbPath)
	cancel()
	if err != nil {
		fmt.Fprintln(errOut, "store unavailable")
		return 4
	}
	defer st.Close()

	server := httpapi.NewServer(ruleIngestor{}, st, httpapi.Deps{
		Records:   records,
		Artifacts: artifacts,
		Hasher:    hasher,
		Store:     st,
	})
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           server.Handler(),
		ReadTimeout:       2 * time.Second,
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      5 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    httpapi.MaxHeaderBytes,
		BaseContext: func(_ net.Listener) context.Context {
			return ctx
		},
	}
	errCh := make(chan error, 1)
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
}

func runToken(args []string, out, errOut io.Writer) int {
	if len(args) == 0 || args[0] != "init" {
		fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
		return 2
	}
	outDir := ""
	for i := 1; i < len(args); i++ {
		if args[i] != "--out-dir" {
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintln(errOut, "missing value for --out-dir")
			return 2
		}
		i++
		outDir = args[i]
	}
	if outDir == "" {
		fmt.Fprintln(errOut, "missing --out-dir")
		return 2
	}
	res, err := authn.InitTokens(outDir)
	if err != nil {
		fmt.Fprintln(errOut, "token init failed")
		return 4
	}
	fmt.Fprintf(out, "tokens_json=%s\n", res.TokensJSON)
	for actor, path := range res.Files {
		fmt.Fprintf(out, "actor=%s token_file=%s\n", actor, path)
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
	if errors.As(err, &syntaxErr) || errors.As(err, &typeErr)  ||
		strings.Contains(err.Error(), "json: unknown field"){
		fmt.Fprintf(errOut, "%s: invalid json\n", stage)
		return 3
	}
	fmt.Fprintf(errOut, "%s: infrastructure error\n", stage)
	return 4
}
EOF

cat > internal/httpapi/server_test.go <<'EOF'
package httpapi_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

type fakeIngestor struct{ calls int }

func (f *fakeIngestor) Ingest(_ context.Context, e events.Event) (events.Decision, error) {
	f.calls++
	action, reason := "observe", "low_severity"
	if e.Severity >= 7 {
		action, reason = "review", "high_severity"
	}
	return events.Decision{EventID: e.ID, Action: action, Reason: reason}, nil
}

func testRecord(actor string, role authn.Role, token string) authn.TokenRecord {
	return authn.TokenRecord{ActorID: actor, Role: role, SHA256: sha256.Sum256([]byte(token))}
}

func testRecords() []authn.TokenRecord {
	return []authn.TokenRecord{
		testRecord("reader-1", authn.Reader, "reader-token"),
		testRecord("operator-1", authn.Operator, "operator-token"),
		testRecord("admin-1", authn.Administrator, "admin-token"),
	}
}

func doReq(t *testing.T, h http.Handler, method, path, token string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, bytes.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func newTestServer(t *testing.T) (http.Handler, *store.Store) {
	t.Helper()
	st, err := store.Open(context.Background(), filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "alpha.txt"), []byte("lab06 fixture alpha\n"), 0o600)
	artifacts, err := tools.NewArtifactReader(dir, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = artifacts.Close() })
	hasher, err := tools.NewHashArtifact(artifacts, tools.MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	ing := &fakeIngestor{}
	h := httpapi.NewServer(ing, st, httpapi.Deps{
		Records:   testRecords(),
		Artifacts: artifacts,
		Hasher:    hasher,
		Store:     st,
	}).Handler()
	return h, st
}

func TestEventsStoredAndDuplicateConflict(t *testing.T) {
	h, _ := newTestServer(t)
	body := []byte(`{"id":"evt-1","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 200 {
		t.Fatalf("first=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 409 {
		t.Fatalf("duplicate=%d", rec.Code)
	}
}

func TestApprovalCycleWithStore(t *testing.T) {
	h, _ := newTestServer(t)
	event := []byte(`{"id":"evt-007","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", event); rec.Code != 200 {
		t.Fatalf("event=%d", rec.Code)
	}
	create := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", create)
	if rec.Code != 201 {
		t.Fatalf("create=%d body=%s", rec.Code, rec.Body.String())
	}
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)

	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`)); rec.Code != 200 {
		t.Fatalf("confirm=%d body=%s", rec.Code, rec.Body.String())
	}
	exec := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	req := httptest.NewRequest("POST", "/v1/tools/mark_reviewed", bytes.NewReader(exec))
	req.Header.Set("Authorization", "Bearer operator-token")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", "key-1")
	rec2 := httptest.NewRecorder()
	h.ServeHTTP(rec2, req)
	if rec2.Code != 200 {
		t.Fatalf("execute=%d body=%s", rec2.Code, rec2.Body.String())
	}

	req2 := httptest.NewRequest("POST", "/v1/tools/mark_reviewed", bytes.NewReader(exec))
	req2.Header.Set("Authorization", "Bearer operator-token")
	req2.Header.Set("Content-Type", "application/json")
	req2.Header.Set("Idempotency-Key", "key-1")
	rec3 := httptest.NewRecorder()
	h.ServeHTTP(rec3, req2)
	if rec3.Code != 200 || rec3.Header().Get("Idempotency-Replayed") != "true" {
		t.Fatalf("replay=%d headers=%v", rec3.Code, rec3.Header())
	}
}
EOF

cat > internal/httpapi/live_test.go <<'EOF'
package httpapi_test

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

func liveCode(t *testing.T, ts *httptest.Server, method, path, token string, body []byte) int {
	t.Helper()
	req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, resp.Body)
	return resp.StatusCode
}

func TestServerLiveCodes(t *testing.T) {
	h, _ := newTestServer(t)
	ts := httptest.NewServer(h)
	defer ts.Close()
	valid := []byte(`{"id":"evt-live","kind":"auth","severity":2,"message":"m"}`)
	checks := []struct {
		name   string
		method string
		path   string
		token  string
		body   []byte
		want   int
	}{
		{"healthz", "GET", "/healthz", "", nil, 200},
		{"readyz", "GET", "/readyz", "", nil, 200},
		{"events_no_auth", "POST", "/v1/events", "", valid, 401},
		{"events_reader", "POST", "/v1/events", "reader-token", valid, 403},
		{"events_operator", "POST", "/v1/events", "operator-token", valid, 200},
		{"not_found", "GET", "/nope", "", nil, 404},
	}
	for _, c := range checks {
		got := liveCode(t, ts, c.method, c.path, c.token, c.body)
		fmt.Printf("%s=%d\n", c.name, got)
		if got != c.want {
			t.Fatalf("%s=%d want %d", c.name, got, c.want)
		}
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
export CGO_ENABLED=1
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
go test -race -count=1 ./...

mkdir -p bin
go build -trimpath -buildvcs=false -o bin/au-guard ./cmd/au-guard
go build -trimpath -buildvcs=false -o bin/artifact-demo ./cmd/artifact-demo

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

go mod tidy
gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab10
bash scripts/check.sh > evidence/lab10/check.txt 2>&1
go test ./internal/store -v > evidence/lab10/store-tests.txt 2>&1
go test ./internal/httpapi -run TestServerLiveCodes -v > evidence/lab10/http-live.txt 2>&1
go list -m github.com/mattn/go-sqlite3 > evidence/lab10/sqlite-version.txt

git add -A
git commit -m "lab10: add SQLite transactions and durable audit"
git tag lab10
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab10
fi
echo "ЛР10 готова: тег lab10"