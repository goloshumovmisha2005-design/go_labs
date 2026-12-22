package observe

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"log/slog"
)

// Стабильные категории ошибок: в журнал не попадает текст ошибки драйвера,
// тело запроса, токен или заголовок Authorization.
const (
	CategoryBadJSON       = "bad_json"
	CategoryDenied        = "denied"
	CategoryDBUnavailable = "db_unavailable"
	CategoryTimeout       = "timeout"
	CategoryInternal      = "internal"
	CategoryNotFound      = "not_found"
	CategoryMethod        = "method_not_allowed"
	CategoryConflict      = "conflict"
	CategoryExpired       = "expired"
	CategoryTooLarge      = "too_large"
	CategoryInvalidEvent  = "invalid_event"
)

func NewLogger(w io.Writer) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, &slog.HandlerOptions{Level: slog.LevelInfo}))
}

func NewID() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return hex.EncodeToString(make([]byte, 16))
	}
	return hex.EncodeToString(raw)
}

type runKey struct{}

func WithRunID(ctx context.Context, id string) context.Context {
	return context.WithValue(ctx, runKey{}, id)
}

func RunID(ctx context.Context) string {
	id, _ := ctx.Value(runKey{}).(string)
	return id
}

// ArgsHash — общий способ хеширования канонических аргументов.
// Метка домена совпадает с tools.CanonicalMarkHash для mark_reviewed.
func ArgsHash(tool string, canonical []byte) string {
	sum := sha256.Sum256(append([]byte("au_guard/"+tool+"/v1\n"), canonical...))
	return hex.EncodeToString(sum[:])
}
