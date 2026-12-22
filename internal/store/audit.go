package store

import (
	"context"
	"fmt"
)

// AuditEntry — безопасная строка журнала: идентификаторы и категории,
// без содержимого события, токенов и сырых аргументов.
type AuditEntry struct {
	Seq         int64
	RequestID   string
	ActorID     string
	Action      string
	TargetID    string
	Outcome     string
	DetailsHash string
	CreatedAt   string
}

// RecordDenial пишет отказ отдельной транзакцией: отклонённая операция
// не должна менять запись события, но след отказа остаётся.
func (s *Store) RecordDenial(
	ctx context.Context, requestID, actorID, action, targetID, reason string,
) error {
	_, err := s.db.ExecContext(ctx,
		`INSERT INTO audit(request_id,actor_id,action,target_id,outcome,details_hash,created_at)
		 VALUES(?,?,?,?, 'deny', ?, ?)`,
		requestID, actorID, action, targetID, reason, stamp(s.clock()),
	)
	if err != nil {
		return fmt.Errorf("insert denial audit: %w", err)
	}
	return nil
}

func (s *Store) AuditEntries(ctx context.Context) ([]AuditEntry, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT seq,request_id,actor_id,action,target_id,outcome,details_hash,created_at
		 FROM audit ORDER BY seq`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []AuditEntry
	for rows.Next() {
		var e AuditEntry
		if err := rows.Scan(&e.Seq, &e.RequestID, &e.ActorID, &e.Action,
			&e.TargetID, &e.Outcome, &e.DetailsHash, &e.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

var countableTables = map[string]bool{
	"events": true, "decisions": true, "audit": true,
	"approvals": true, "idempotency_keys": true, "review_actions": true,
}

// CountRows читает размер таблицы только из фиксированного allowlist:
// имя таблицы никогда не приходит из запроса.
func (s *Store) CountRows(ctx context.Context, table string) (int, error) {
	if !countableTables[table] {
		return 0, fmt.Errorf("table %q is not countable", table)
	}
	var n int
	err := s.db.QueryRowContext(ctx, "SELECT COUNT(*) FROM "+table).Scan(&n)
	return n, err
}
