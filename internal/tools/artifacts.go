package tools

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"syscall"
)

// DefaultMaxArtifactBytes — жёсткий предел чтения артефакта на этой ступени.
const DefaultMaxArtifactBytes int64 = 64 * 1024

var (
	ErrInvalidArtifactPath = errors.New("invalid artifact path")
	ErrNotRegular          = errors.New("artifact is not a regular file")
	ErrArtifactTooLarge    = errors.New("artifact too large")
	ErrArtifactChanged     = errors.New("artifact changed during read")
)

// ArtifactReader владеет уже открытым доверенным корнем.
// Путь корня не принимается из запроса: имя события выбирает только имя внутри root.
type ArtifactReader struct {
	root     *os.Root
	maxBytes int64
	reportMu sync.Mutex
}

func NewArtifactReader(dir string, maxBytes int64) (*ArtifactReader, error) {
	if maxBytes != DefaultMaxArtifactBytes {
		return nil, fmt.Errorf("artifact limit must be %d: %w",
			DefaultMaxArtifactBytes, ErrInvalidArtifactPath)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, pathSafeError("open artifact root", err)
	}
	return &ArtifactReader{root: root, maxBytes: maxBytes}, nil
}

func (r *ArtifactReader) Close() error { return r.root.Close() }

// pathSafeError сохраняет причину (errno), но не переносит пути в текст ошибки.
func pathSafeError(op string, err error) error {
	var pe *os.PathError
	if errors.As(err, &pe) {
		return fmt.Errorf("%s: %w", op, pe.Err)
	}
	var le *os.LinkError
	if errors.As(err, &le) {
		return fmt.Errorf("%s: %w", op, le.Err)
	}
	return fmt.Errorf("%s: %w", op, err)
}

func validateArtifactName(name string) error {
	if name == "" || len(name) > 256 {
		return fmt.Errorf("artifact name length: %w", ErrInvalidArtifactPath)
	}
	if strings.HasPrefix(name, "/") {
		return fmt.Errorf("artifact name is absolute: %w", ErrInvalidArtifactPath)
	}
	if strings.ContainsAny(name, "\\\x00") {
		return fmt.Errorf("artifact name has forbidden byte: %w", ErrInvalidArtifactPath)
	}
	for _, part := range strings.Split(name, "/") {
		if part == "" || part == "." || part == ".." {
			return fmt.Errorf("artifact name has forbidden segment: %w", ErrInvalidArtifactPath)
		}
	}
	return nil
}

// openRegular открывает объект внутри root и проверяет тип по дескриптору.
// O_NONBLOCK нужен, чтобы открытие FIFO не ждало писателя до Stat.
func (r *ArtifactReader) openRegular(ctx context.Context, name string) (*os.File, int64, error) {
	if err := ctx.Err(); err != nil {
		return nil, 0, fmt.Errorf("open artifact: %w", err)
	}
	if err := validateArtifactName(name); err != nil {
		return nil, 0, err
	}
	f, err := r.root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, 0, pathSafeError("open artifact", err)
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, 0, pathSafeError("stat artifact", err)
	}
	if !info.Mode().IsRegular() {
		_ = f.Close()
		return nil, 0, ErrNotRegular
	}
	if info.Size() < 0 || info.Size() > r.maxBytes {
		_ = f.Close()
		return nil, 0, ErrArtifactTooLarge
	}
	return f, info.Size(), nil
}

func (r *ArtifactReader) Read(ctx context.Context, name string) ([]byte, error) {
	f, _, err := r.openRegular(ctx, name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, r.maxBytes+1))
	if err != nil {
		return nil, pathSafeError("read artifact", err)
	}
	if int64(len(data)) > r.maxBytes {
		return nil, ErrArtifactTooLarge
	}
	if err := ctx.Err(); err != nil {
		return nil, fmt.Errorf("read artifact: %w", err)
	}
	return data, nil
}

type ArtifactDigest struct {
	Path   string `json:"path"`
	Bytes  int    `json:"bytes"`
	SHA256 string `json:"sha256"`
}

// Digest вычисляет SHA-256 стандартной библиотекой и не изменяет файл.
func (r *ArtifactReader) Digest(ctx context.Context, name string) (ArtifactDigest, error) {
	data, err := r.Read(ctx, name)
	if err != nil {
		return ArtifactDigest{}, err
	}
	sum := sha256.Sum256(data)
	return ArtifactDigest{
		Path:   name,
		Bytes:  len(data),
		SHA256: hex.EncodeToString(sum[:]),
	}, nil
}
