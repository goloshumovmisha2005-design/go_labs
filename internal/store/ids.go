package store

import (
	"context"
	"database/sql"
	"errors"
)

func newID() string {
	raw := make([]byte, 16)
	if _, err := readRand(raw); err != nil {
		return "00000000000000000000000000000000"
	}
	return hexEncode(raw)
}

// IdempotencyLookup позволяет HTTP-обработчику вернуть сохранённый результат
// до попытки потребить approval: повтор с тем же ключом не должен трогать
// уже consumed заявку.
func (s *Store) IdempotencyLookup(ctx context.Context, actorID, key, tool, argsHash string) ([]byte, bool, error) {
	var t2, h2, r2 string
	err := s.db.QueryRowContext(ctx,
		"SELECT tool_name,args_hash,result_json FROM idempotency_keys WHERE actor_id=? AND key=?",
		actorID, key).Scan(&t2, &h2, &r2)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	if t2 != tool || h2 != argsHash {
		return nil, false, ErrIdempotencyConflict
	}
	return []byte(r2), true, nil
}
