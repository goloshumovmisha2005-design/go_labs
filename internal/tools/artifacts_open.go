package tools

import (
	"context"
	"os"
)

// OpenRegular передаёт владение уже открытым дескриптором вызывающему коду.
// Вызывающий обязан закрыть файл при любом исходе.
// Size — ранний фильтр, а не гарантия: фактическое чтение ограничивается max+1.
func (r *ArtifactReader) OpenRegular(ctx context.Context, name string) (*os.File, int64, error) {
	return r.openRegular(ctx, name)
}
