package agent

import (
	"context"
	"database/sql"
)

// sqlExecResult адаптирует sql.Result к минимальному интерфейсу execResult.
type execResult interface {
	RowsAffected() (int64, error)
}

type sqlExecer struct{ tx *sql.Tx }

func (s sqlExecer) ExecContext(ctx context.Context, query string, args ...any) (execResult, error) {
	return s.tx.ExecContext(ctx, query, args...)
}
