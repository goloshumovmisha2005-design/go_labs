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
