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
	now  func() time.Time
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
	ArgsHash   string
	ApprovalID string
}

type ActionResult struct {
	JSON     []byte
	Replayed bool
}

// SetClock подменяет часы. Вызывать до конкурентного использования Store.
func (s *Store) SetClock(now func() time.Time) { s.now = now }

func (s *Store) clock() time.Time {
	if s.now != nil {
		return s.now().UTC()
	}
	return time.Now().UTC()
}

func stamp(t time.Time) string { return t.UTC().Format(time.RFC3339Nano) }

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
	u := url.URL{Scheme: "file", Path: path, RawQuery: "_foreign_keys=on&_busy_timeout=5000"}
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
	for _, m := range []struct {
		version int
		name    string
	}{
		{1, "migrations/001_core.sql"},
		{2, "migrations/002_controls.sql"},
	} {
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
			m.version, stamp(s.clock()),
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
	now := stamp(s.clock())
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO events(id,kind,severity,message,artifact,created_at) VALUES(?,?,?,?,?,?)`,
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
	now := s.clock()
	a := Approval{
		ID: newID(), ActorID: actorID, Tool: tool, TargetID: targetID,
		ArgsHash: argsHash, Status: "pending", CreatedAt: now, ExpiresAt: now.Add(ttl),
	}
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO approvals(id,actor_id,tool_name,target_id,args_hash,status,created_at,expires_at)
		 VALUES(?,?,?,?,?,?,?,?)`,
		a.ID, a.ActorID, a.Tool, a.TargetID, a.ArgsHash, a.Status,
		stamp(a.CreatedAt), stamp(a.ExpiresAt),
	)
	if err != nil {
		return Approval{}, err
	}
	return a, nil
}

func scanApproval(row interface {
	Scan(...any) error
}) (Approval, error) {
	var a Approval
	var created, expires string
	var confirmer, confirmed, consumed sql.NullString
	err := row.Scan(&a.ID, &a.ActorID, &confirmer, &a.Tool, &a.TargetID, &a.ArgsHash,
		&a.Status, &created, &expires, &confirmed, &consumed)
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

const approvalColumns = `id,actor_id,confirmer_id,tool_name,target_id,args_hash,status,
	created_at,expires_at,confirmed_at,consumed_at`

func (s *Store) GetApproval(ctx context.Context, id string) (Approval, error) {
	a, err := scanApproval(s.db.QueryRowContext(ctx,
		"SELECT "+approvalColumns+" FROM approvals WHERE id=?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return Approval{}, ErrNotFound
	}
	return a, err
}

func getApprovalTx(ctx context.Context, tx *sql.Tx, id string) (Approval, error) {
	a, err := scanApproval(tx.QueryRowContext(ctx,
		"SELECT "+approvalColumns+" FROM approvals WHERE id=?", id))
	if errors.Is(err, sql.ErrNoRows) {
		return Approval{}, ErrNotFound
	}
	return a, err
}

// markExpired выполняется отдельной транзакцией: отказ не должен менять
// основную запись, но факт истечения срока фиксируется.
func (s *Store) markExpired(ctx context.Context, id string) {
	_, _ = s.db.ExecContext(ctx,
		`UPDATE approvals SET status='expired'
		 WHERE id=? AND status IN('pending','confirmed')`, id)
}

// markExpiredTx фиксирует истечение внутри уже открытой транзакции:
// при MaxOpenConns(1) отдельное соединение недоступно до её завершения.
func markExpiredTx(ctx context.Context, tx *sql.Tx, id string) {
	_, _ = tx.ExecContext(ctx,
		`UPDATE approvals SET status='expired'
		 WHERE id=? AND status IN('pending','confirmed')`, id)
	_ = tx.Commit()
}

// classifyApproval вызывается, когда условный UPDATE не изменил ни одной строки.
func (s *Store) classifyApproval(ctx context.Context, tx *sql.Tx, id, actorID string) error {
	a, err := getApprovalTx(ctx, tx, id)
	if err != nil {
		return err
	}
	if a.ActorID != actorID {
		return ErrForbidden
	}
	if a.Status == "expired" {
		return ErrExpired
	}
	if !s.clock().Before(a.ExpiresAt) {
		return ErrExpired
	}
	if a.Status == "consumed" {
		return ErrConflict
	}
	return ErrConflict
}

// ConfirmApproval — независимое подтверждение другим actor с ролью administrator.
// Срок сравнивается в Go: RFC3339Nano отбрасывает нули дроби, поэтому
// лексикографическое сравнение строк в SQL давало бы ложные отказы.
func (s *Store) ConfirmApproval(ctx context.Context, id string, confirmer authn.Principal) error {
	if confirmer.Role != authn.Administrator {
		return ErrForbidden
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	a, err := getApprovalTx(ctx, tx, id)
	if err != nil {
		return err
	}
	if a.ActorID == confirmer.ActorID {
		return ErrForbidden
	}
	if a.Status == "expired" {
		return ErrExpired
	}
	if !s.clock().Before(a.ExpiresAt) {
		markExpiredTx(ctx, tx, id)
		return ErrExpired
	}
	if !s.clock().After(a.CreatedAt) {
		markExpiredTx(ctx, tx, id)
		return ErrExpired
	}
	if a.Status != "pending" {
		if a.Status == "expired" {
			return ErrExpired
		}
		return ErrConflict
	}
	now := stamp(s.clock())
	res, err := tx.ExecContext(ctx,
		`UPDATE approvals SET status='confirmed', confirmer_id=?, confirmed_at=?
		 WHERE id=? AND actor_id<>? AND status='pending'`,
		confirmer.ActorID, now, id, confirmer.ActorID,
	)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		fresh, err := getApprovalTx(ctx, tx, id)
		if err != nil {
			return err
		}
		if fresh.Status == "expired" {
			return ErrExpired
		}
		return ErrConflict
	}
	return tx.Commit()
}

func consumeApprovalTx(
	ctx context.Context, tx *sql.Tx, now time.Time,
	id string, actor authn.Principal, tool, targetID, argsHash string,
) error {
	res, err := tx.ExecContext(ctx,
		`UPDATE approvals SET status='consumed', consumed_at=?
		 WHERE id=? AND actor_id=? AND tool_name=? AND target_id=? AND args_hash=?
		   AND status='confirmed'`,
		stamp(now), id, actor.ActorID, tool, targetID, argsHash,
	)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 1 {
		return nil
	}
	a, err := getApprovalTx(ctx, tx, id)
	if err != nil {
		return err
	}
	if a.ActorID != actor.ActorID || a.Tool != tool || a.TargetID != targetID || a.ArgsHash != argsHash {
		return ErrForbidden
	}
	if a.Status == "expired" {
		return ErrExpired
	}
	if !now.Before(a.ExpiresAt) {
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
	now := s.clock()
	a, err := getApprovalTx(ctx, tx, id)
	if err != nil {
		return err
	}
	if a.Status != "expired" && !now.Before(a.ExpiresAt) {
		markExpiredTx(ctx, tx, id)
		return ErrExpired
	}
	if err := consumeApprovalTx(ctx, tx, now, id, actor, tool, targetID, argsHash); err != nil {
		return err
	}
	return tx.Commit()
}

// ExecuteAction связывает approval, эффект, audit и ключ идемпотентности
// одной транзакцией. target_id берётся из строки approval, а не из ключа
// идемпотентности: ключ выбирает клиент и не обязан совпадать с event_id.
func (s *Store) ExecuteAction(
	ctx context.Context, req ActionRequest,
	apply func(context.Context, *sql.Tx) ([]byte, error),
) (ActionResult, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return ActionResult{}, err
	}
	defer tx.Rollback()

	now := s.clock()
	target := req.Key
	if req.ApprovalID != "" {
		if err := tx.QueryRowContext(ctx,
			"SELECT target_id FROM approvals WHERE id=?", req.ApprovalID,
		).Scan(&target); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return ActionResult{}, ErrNotFound
			}
			return ActionResult{}, err
		}
		actor := authn.Principal{ActorID: req.ActorID, Role: authn.Operator}
		if err := consumeApprovalTx(ctx, tx, now, req.ApprovalID, actor, req.Tool, target, req.ArgsHash); err != nil {
			return ActionResult{}, err
		}
	}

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

	raw, err := apply(ctx, tx)
	if err != nil {
		return ActionResult{}, err
	}
	if req.ApprovalID != "" {
		var effectTarget string
		e := tx.QueryRowContext(ctx,
			"SELECT event_id FROM review_actions WHERE approval_id=?", req.ApprovalID,
		).Scan(&effectTarget)
		if e == nil && effectTarget != target {
			return ActionResult{}, ErrForbidden
		}
	}
	st := stamp(now)
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO audit(request_id,actor_id,action,target_id,outcome,details_hash,created_at)
		 VALUES(?,?,?,?,?,?,?)`,
		newID(), req.ActorID, req.Tool, target, "allowed", req.ArgsHash, st,
	); err != nil {
		return ActionResult{}, err
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO idempotency_keys(actor_id,key,tool_name,args_hash,state,result_json,created_at)
		 VALUES(?,?,?,?, 'complete', ?, ?)`,
		req.ActorID, req.Key, req.Tool, req.ArgsHash, string(raw), st,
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
