package tools

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"time"
)

const (
	hashBinary      = "/usr/bin/sha256sum"
	hashOutputLimit = 4096
	MaxHashTimeout  = 2 * time.Second
)

var (
	ErrHashTimeout        = errors.New("hash tool timeout")
	ErrHashCanceled       = errors.New("hash tool canceled")
	ErrHashExit           = errors.New("hash tool failed")
	ErrHashInfrastructure = errors.New("hash tool infrastructure failure")
	ErrHashOutputTooLarge = errors.New("hash tool output too large")
	ErrHashOutputFormat   = errors.New("hash tool output format")
)

type HashResult struct {
	Path   string `json:"path"`
	SHA256 string `json:"sha256"`
	Bytes  int64  `json:"bytes"`
}

// processRunner — внутренний шов для тестов timeout/классификации.
// Он не расширяет публичные полномочия: снаружи executable задать нельзя.
type processRunner interface {
	Run(ctx context.Context, stdin io.Reader, stdout, stderr io.Writer) error
}

func newHashCmd(ctx context.Context) *exec.Cmd {
	cmd := exec.CommandContext(ctx, hashBinary, "-")
	cmd.Env = []string{"LC_ALL=C", "LANG=C"}
	return cmd
}

type sha256Runner struct{}

func (sha256Runner) Run(ctx context.Context, stdin io.Reader, stdout, stderr io.Writer) error {
	cmd := newHashCmd(ctx)
	cmd.Stdin = stdin
	cmd.Stdout = stdout
	cmd.Stderr = stderr
	return cmd.Run()
}

type HashArtifact struct {
	reader  *ArtifactReader
	timeout time.Duration
	runner  processRunner
}

func NewHashArtifact(r *ArtifactReader, timeout time.Duration) (*HashArtifact, error) {
	if r == nil {
		return nil, fmt.Errorf("hash artifact reader: %w", ErrInvalidArtifactPath)
	}
	if timeout <= 0 || timeout > MaxHashTimeout {
		return nil, fmt.Errorf("hash timeout must be in (0, %s]", MaxHashTimeout)
	}
	return &HashArtifact{reader: r, timeout: timeout, runner: sha256Runner{}}, nil
}

// cappedBuffer принимает весь вывод, но хранит только префикс лимита.
// Возвращает len(p), nil — иначе копирование остановится и child заблокируется на pipe.
type cappedBuffer struct {
	limit    int
	buf      bytes.Buffer
	overflow bool
}

func (w *cappedBuffer) Write(p []byte) (int, error) {
	room := w.limit - w.buf.Len()
	if room > 0 {
		if room > len(p) {
			room = len(p)
		}
		_, _ = w.buf.Write(p[:room])
	}
	if room < len(p) {
		w.overflow = true
	}
	return len(p), nil
}

// boundedReader передаёт не более max+1 байт и считает фактически прочитанное.
type boundedReader struct {
	r   io.Reader
	max int64
	n   int64
}

func (b *boundedReader) Read(p []byte) (int, error) {
	remain := b.max + 1 - b.n
	if remain <= 0 {
		return 0, io.EOF
	}
	if int64(len(p)) > remain {
		p = p[:remain]
	}
	n, err := b.r.Read(p)
	b.n += int64(n)
	return n, err
}

func classifyRunError(toolCtx context.Context, err error) error {
	if errors.Is(err, context.DeadlineExceeded) ||
		errors.Is(toolCtx.Err(), context.DeadlineExceeded) {
		return fmt.Errorf("%w: %w", ErrHashTimeout, context.DeadlineExceeded)
	}
	if errors.Is(err, context.Canceled) || errors.Is(toolCtx.Err(), context.Canceled) {
		return fmt.Errorf("%w: %w", ErrHashCanceled, context.Canceled)
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return fmt.Errorf("%w: exit %d", ErrHashExit, ee.ExitCode())
	}
	return fmt.Errorf("%w", ErrHashInfrastructure)
}

// parseDigest требует ровно одну строку, 64 lowercase hex и маркер stdin "-".
// GNU coreutils печатает два пробела перед "-", поэтому разделитель пробельный.
func parseDigest(out []byte) (string, error) {
	if len(out) == 0 || out[len(out)-1] != '\n' {
		return "", ErrHashOutputFormat
	}
	line := out[:len(out)-1]
	if bytes.ContainsAny(line, "\n\r") {
		return "", ErrHashOutputFormat
	}
	fields := bytes.Fields(line)
	if len(fields) != 2 || !bytes.Equal(fields[1], []byte("-")) {
		return "", ErrHashOutputFormat
	}
	d := fields[0]
	if len(d) != 64 {
		return "", ErrHashOutputFormat
	}
	for _, c := range d {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return "", ErrHashOutputFormat
		}
	}
	return string(d), nil
}

func (h *HashArtifact) Run(ctx context.Context, name string) (HashResult, error) {
	f, size, err := h.reader.OpenRegular(ctx, name)
	if err != nil {
		return HashResult{}, err
	}
	defer f.Close()

	toolCtx, cancel := context.WithTimeout(ctx, h.timeout)
	defer cancel()

	bounded := &boundedReader{r: f, max: h.reader.maxBytes}
	stdout := &cappedBuffer{limit: hashOutputLimit}
	stderr := &cappedBuffer{limit: hashOutputLimit}

	if err := h.runner.Run(toolCtx, bounded, stdout, stderr); err != nil {
		return HashResult{}, classifyRunError(toolCtx, err)
	}
	if bounded.n > h.reader.maxBytes {
		return HashResult{}, ErrArtifactTooLarge
	}
	if bounded.n != size {
		return HashResult{}, ErrArtifactChanged
	}
	if stdout.overflow || stderr.overflow {
		return HashResult{}, ErrHashOutputTooLarge
	}
	digest, err := parseDigest(stdout.buf.Bytes())
	if err != nil {
		return HashResult{}, err
	}
	return HashResult{Path: name, SHA256: digest, Bytes: bounded.n}, nil
}

// RunAndReport обновляет отчёт только после успешной проверки digest.
func (h *HashArtifact) RunAndReport(ctx context.Context, eventID, name string) (HashResult, error) {
	res, err := h.Run(ctx, name)
	if err != nil {
		return HashResult{}, err
	}
	err = h.reader.UpdateReport(func(rep *ArtifactReport) error {
		if rep.EventID != eventID || rep.Artifact != name {
			return fmt.Errorf("report binding mismatch: %w", ErrReportFormat)
		}
		rep.Bytes = int(res.Bytes)
		rep.SHA256 = res.SHA256
		rep.Status = "hashed"
		return nil
	})
	if err != nil {
		return HashResult{}, err
	}
	return res, nil
}
