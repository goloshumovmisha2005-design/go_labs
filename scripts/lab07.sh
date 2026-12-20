#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/tools/artifacts.go ] || { echo "Сначала ЛР6"; exit 1; }
mkdir -p evidence/lab07

if [ ! -x /usr/bin/sha256sum ]; then
  echo "ВНИМАНИЕ: /usr/bin/sha256sum отсутствует."
  echo "Тесты digest/timeout будут пропущены с записанной причиной; границы файла и writer проверяются."
fi

cat > internal/tools/artifacts_open.go <<'EOF'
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
EOF

cat > internal/tools/hash_artifact.go <<'EOF'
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
EOF

cat > internal/tools/hash_artifact_test.go <<'EOF'
package tools

import (
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

const alphaContent = "lab06 fixture alpha\n"
const alphaDigest = "a5063a52898ce0d67a3ebed2dc17398783a76f42143c68a0466c22ef1c3c258b"

type hashFixture struct {
	base string
	root string
}

func newHashFixture(t *testing.T) hashFixture {
	t.Helper()
	base := t.TempDir()
	root := filepath.Join(base, "root")
	if err := os.MkdirAll(filepath.Join(root, "nested"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "alpha.txt"), []byte(alphaContent), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(base, "outside.txt"), []byte("outside fixture only"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../outside.txt", filepath.Join(root, "escape-link.txt")); err != nil {
		t.Fatal(err)
	}
	return hashFixture{base: base, root: root}
}

func newHashTool(t *testing.T, f hashFixture) (*HashArtifact, *ArtifactReader) {
	t.Helper()
	r, err := NewArtifactReader(f.root, DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close() })
	h, err := NewHashArtifact(r, MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	return h, r
}

func requireSha256sum(t *testing.T) {
	t.Helper()
	if _, err := os.Stat(hashBinary); err != nil {
		t.Skipf("инфраструктурное ограничение стенда: %s недоступен; границы файла и writer проверены отдельными тестами", hashBinary)
	}
}

// countingRunner доказывает, что процесс не запускался.
type countingRunner struct {
	calls int
	err   error
}

func (c *countingRunner) Run(context.Context, io.Reader, io.Writer, io.Writer) error {
	c.calls++
	return c.err
}

type blockingRunner struct{}

func (blockingRunner) Run(ctx context.Context, _ io.Reader, _, _ io.Writer) error {
	<-ctx.Done()
	return ctx.Err()
}

type floodRunner struct{ n int }

func (f floodRunner) Run(_ context.Context, stdin io.Reader, stdout, _ io.Writer) error {
	_, _ = io.Copy(io.Discard, stdin)
	_, _ = stdout.Write([]byte(strings.Repeat("x", f.n)))
	return nil
}

func TestHashAlphaDigest(t *testing.T) {
	requireSha256sum(t)
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	res, err := h.Run(context.Background(), "alpha.txt")
	if err != nil {
		t.Fatalf("hash: %v", err)
	}
	if res.SHA256 != alphaDigest {
		t.Fatalf("digest=%s want %s", res.SHA256, alphaDigest)
	}
	if res.Path != "alpha.txt" || res.Bytes != int64(len(alphaContent)) {
		t.Fatalf("result=%+v", res)
	}
}

func TestHashRejectsPathsWithoutStartingProcess(t *testing.T) {
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	spy := &countingRunner{}
	h.runner = spy
	cases := []string{
		"", "..", "../outside.txt", "nested", "escape-link.txt",
		"a\\b", "a\x00b", filepath.Join(f.base, "outside.txt"),
	}
	for _, name := range cases {
		if _, err := h.Run(context.Background(), name); err == nil {
			t.Fatalf("path %q must be rejected", name)
		}
	}
	if spy.calls != 0 {
		t.Fatalf("process started %d times for rejected paths", spy.calls)
	}
}

func TestHashCommandHasNoPathInArgvAndMinimalEnv(t *testing.T) {
	cmd := newHashCmd(context.Background())
	if len(cmd.Args) != 2 || cmd.Args[0] != hashBinary || cmd.Args[1] != "-" {
		t.Fatalf("argv=%v", cmd.Args)
	}
	if len(cmd.Env) != 2 || cmd.Env[0] != "LC_ALL=C" || cmd.Env[1] != "LANG=C" {
		t.Fatalf("env=%v", cmd.Env)
	}
	if cmd.Dir != "" {
		t.Fatalf("cmd.Dir must not be set from input: %q", cmd.Dir)
	}
}

func TestCappedBufferBoundaries(t *testing.T) {
	w := &cappedBuffer{limit: 8}
	n, err := w.Write([]byte("12345678"))
	if n != 8 || err != nil || w.overflow {
		t.Fatalf("exact limit: n=%d err=%v overflow=%v", n, err, w.overflow)
	}
	n, err = w.Write([]byte("9"))
	if n != 1 || err != nil || !w.overflow {
		t.Fatalf("limit+1: n=%d err=%v overflow=%v", n, err, w.overflow)
	}
	if w.buf.Len() != 8 {
		t.Fatalf("stored=%d want 8", w.buf.Len())
	}

	chunked := &cappedBuffer{limit: 5}
	for _, part := range []string{"ab", "cd", "ef", "gh"} {
		n, err := chunked.Write([]byte(part))
		if n != len(part) || err != nil {
			t.Fatalf("chunk %q: n=%d err=%v", part, n, err)
		}
	}
	if chunked.buf.String() != "abcde" || !chunked.overflow {
		t.Fatalf("chunked buf=%q overflow=%v", chunked.buf.String(), chunked.overflow)
	}
}

func TestBoundedReaderCountsAndStops(t *testing.T) {
	b := &boundedReader{r: strings.NewReader(strings.Repeat("A", 20)), max: 10}
	data, err := io.ReadAll(b)
	if err != nil {
		t.Fatal(err)
	}
	if len(data) != 11 || b.n != 11 {
		t.Fatalf("read=%d n=%d, want max+1=11", len(data), b.n)
	}
}

func TestHashTimeoutIsClassified(t *testing.T) {
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	h.timeout = 100 * time.Millisecond
	h.runner = blockingRunner{}
	_, err := h.Run(context.Background(), "alpha.txt")
	if !errors.Is(err, ErrHashTimeout) || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("want ErrHashTimeout+DeadlineExceeded, got %v", err)
	}
}

func TestHashCancelIsClassified(t *testing.T) {
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	h.runner = blockingRunner{}
	ctx, cancel := context.WithCancel(context.Background())
	go cancel()
	_, err := h.Run(ctx, "alpha.txt")
	if !errors.Is(err, ErrHashCanceled) && !errors.Is(err, ErrHashTimeout) {
		t.Fatalf("want cancel classification, got %v", err)
	}
}

func TestHashExitErrorIsClassified(t *testing.T) {
	requireSha256sum(t)
	// Настоящий *exec.ExitError получаем от фиксированной утилиты с неверным флагом.
	err := exec.Command(hashBinary, "--definitely-not-a-flag").Run()
	var ee *exec.ExitError
	if !errors.As(err, &ee) {
		t.Skipf("не удалось получить ExitError на этом стенде: %v", err)
	}
	got := classifyRunError(context.Background(), err)
	if !errors.Is(got, ErrHashExit) {
		t.Fatalf("want ErrHashExit, got %v", got)
	}
	if strings.Contains(got.Error(), "sha256sum:") {
		t.Fatal("stderr must not be included in error text")
	}
}

func TestHashStdoutOverflowRejected(t *testing.T) {
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	h.runner = floodRunner{n: hashOutputLimit + 1}
	if _, err := h.Run(context.Background(), "alpha.txt"); !errors.Is(err, ErrHashOutputTooLarge) {
		t.Fatalf("want ErrHashOutputTooLarge, got %v", err)
	}
}

func TestParseDigestStrict(t *testing.T) {
	good := alphaDigest + "  -\n"
	if d, err := parseDigest([]byte(good)); err != nil || d != alphaDigest {
		t.Fatalf("two spaces must parse: %v", err)
	}
	if _, err := parseDigest([]byte(alphaDigest + " -\n")); err != nil {
		t.Fatalf("one space must parse: %v", err)
	}
	bad := []string{
		"",
		alphaDigest + "  -",
		alphaDigest + "  other\n",
		strings.ToUpper(alphaDigest) + "  -\n",
		alphaDigest[:63] + "  -\n",
		alphaDigest + "  -\n" + alphaDigest + "  -\n",
		"zz" + alphaDigest[2:] + "  -\n",
	}
	for _, s := range bad {
		if _, err := parseDigest([]byte(s)); !errors.Is(err, ErrHashOutputFormat) {
			t.Fatalf("must reject %q, got %v", s, err)
		}
	}
}

type growingRunner struct{ path string }

func (g growingRunner) Run(_ context.Context, stdin io.Reader, stdout, _ io.Writer) error {
	fh, err := os.OpenFile(g.path, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, _ = fh.WriteString("A")
	_ = fh.Close()
	_, _ = io.Copy(io.Discard, stdin)
	_, _ = stdout.Write([]byte(alphaDigest + "  -\n"))
	return nil
}

func TestHashRejectsFileGrownAfterStat(t *testing.T) {
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	p := filepath.Join(f.root, "boundary.txt")
	if err := os.WriteFile(p, []byte(strings.Repeat("A", 65536)), 0o600); err != nil {
		t.Fatal(err)
	}
	h.runner = growingRunner{path: p}
	if _, err := h.Run(context.Background(), "boundary.txt"); !errors.Is(err, ErrArtifactTooLarge) {
		t.Fatalf("want ErrArtifactTooLarge, got %v", err)
	}
}

func TestInjectionMarkerNotCreated(t *testing.T) {
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	spy := &countingRunner{}
	h.runner = spy
	marker := filepath.Join(t.TempDir(), "should-not-exist")
	for _, name := range []string{
		"alpha.txt; touch " + marker,
		"$(touch " + marker + ")",
	} {
		if _, err := h.Run(context.Background(), name); err == nil {
			t.Fatalf("injection path %q must be rejected", name)
		}
		if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("marker was created by %q", name)
		}
	}
	if spy.calls != 0 {
		t.Fatal("process must not start for injection paths")
	}
}

func TestHashParallelStable(t *testing.T) {
	requireSha256sum(t)
	f := newHashFixture(t)
	h, _ := newHashTool(t, f)
	var wg sync.WaitGroup
	results := make(chan string, 2)
	errs := make(chan error, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			res, err := h.Run(context.Background(), "alpha.txt")
			if err != nil {
				errs <- err
				return
			}
			results <- res.SHA256
		}()
	}
	wg.Wait()
	close(results)
	close(errs)
	for err := range errs {
		t.Fatalf("parallel hash: %v", err)
	}
	var got []string
	for d := range results {
		got = append(got, d)
	}
	if len(got) != 2 || got[0] != alphaDigest || got[1] != alphaDigest {
		t.Fatalf("unstable digests: %v", got)
	}
}

func TestHashUpdatesReportAtomically(t *testing.T) {
	requireSha256sum(t)
	f := newHashFixture(t)
	h, r := newHashTool(t, f)
	err := r.WriteReport(ArtifactReport{
		EventID: "demo_1", Artifact: "alpha.txt",
		Bytes: int(len(alphaContent)), SHA256: "", Status: "read",
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.RunAndReport(context.Background(), "demo_1", "alpha.txt"); err != nil {
		t.Fatal(err)
	}
	rep, err := r.ReadReport()
	if err != nil {
		t.Fatal(err)
	}
	if rep.SHA256 != alphaDigest || rep.Status != "hashed" {
		t.Fatalf("report=%+v", rep)
	}
	raw, err := os.ReadFile(filepath.Join(f.root, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "lab06 fixture alpha") {
		t.Fatal("report leaked artifact content")
	}
	info, err := os.Stat(filepath.Join(f.root, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		t.Fatalf("report mode=%o", info.Mode().Perm())
	}
}

func TestHashFailureDoesNotWriteDigest(t *testing.T) {
	f := newHashFixture(t)
	h, r := newHashTool(t, f)
	h.runner = &countingRunner{err: errors.New("start failure")}
	err := r.WriteReport(ArtifactReport{
		EventID: "demo_1", Artifact: "alpha.txt", Bytes: 20, SHA256: "", Status: "read",
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := h.RunAndReport(context.Background(), "demo_1", "alpha.txt"); err == nil {
		t.Fatal("want failure")
	}
	rep, err := r.ReadReport()
	if err != nil {
		t.Fatal(err)
	}
	if rep.SHA256 != "" || rep.Status != "read" {
		t.Fatalf("false digest written: %+v", rep)
	}
}

func TestNewHashArtifactRejectsLongTimeout(t *testing.T) {
	f := newHashFixture(t)
	r, err := NewArtifactReader(f.root, DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	if _, err := NewHashArtifact(r, 3*time.Second); err == nil {
		t.Fatal("timeout above 2s must be rejected")
	}
	if _, err := NewHashArtifact(r, 0); err == nil {
		t.Fatal("zero timeout must be rejected")
	}
}
EOF

cat > internal/config/hash_timeout.go <<'EOF'
package config

import (
	"fmt"
	"time"
)

// MaxHashTimeout — верхняя граница общего времени hash_artifact.
// CLI не может поднять её выше 2 секунд.
const MaxHashTimeout = 2 * time.Second

func (c Config) validateHashTimeout() error {
	if c.HashTimeout < 100*time.Millisecond || c.HashTimeout > MaxHashTimeout {
		return fmt.Errorf("config hash timeout: %w", ErrInvalidConfig)
	}
	return nil
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/config/config.go")
s = p.read_text()
if "HashTimeout" not in s:
    s = s.replace("\tTimeout      time.Duration\n",
                  "\tTimeout      time.Duration\n\tHashTimeout  time.Duration\n", 1)
    s = s.replace("\t\tTimeout:      5 * time.Second,\n",
                  "\t\tTimeout:      5 * time.Second,\n\t\tHashTimeout:  2 * time.Second,\n", 1)
    s = s.replace("\treturn nil\n}\n",
                  "\tif err := c.validateHashTimeout(); err != nil {\n\t\treturn err\n\t}\n\treturn nil\n}\n", 1)
p.write_text(s)
PY

cat > internal/config/hash_timeout_test.go <<'EOF'
package config_test

import (
	"testing"
	"time"

	"example.org/auguard/internal/config"
)

func TestHashTimeoutBoundaries(t *testing.T) {
	cases := []struct {
		name    string
		d       time.Duration
		wantErr bool
	}{
		{"below", 99 * time.Millisecond, true},
		{"min", 100 * time.Millisecond, false},
		{"max", 2 * time.Second, false},
		{"above", 2*time.Second + time.Nanosecond, true},
		{"zero", 0, true},
		{"negative", -time.Second, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := config.Default()
			c.HashTimeout = tc.d
			err := c.Validate()
			if tc.wantErr && err == nil {
				t.Fatal("want error")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("want valid, got %v", err)
			}
		})
	}
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/cli/run.go")
s = p.read_text()
if "--hash-timeout" not in s:
    s = s.replace('case "--input", "--workers", "--queue", "--max-events", "--timeout":',
                  'case "--input", "--workers", "--queue", "--max-events", "--timeout", "--hash-timeout":', 1)
    old = '''		case "--timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid timeout")
				return 2
			}
			cfg.Timeout = d
		}'''
    new = '''		case "--timeout":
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
		}'''
    assert old in s, "run.go: не найден блок --timeout"
    s = s.replace(old, new, 1)
    s = s.replace('[--timeout D]")', '[--timeout D] [--hash-timeout D]")', 1)
p.write_text(s)
PY

cat > internal/cli/hash_timeout_test.go <<'EOF'
package cli_test

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func TestHashTimeoutFlagCannotExceedTwoSeconds(t *testing.T) {
	for _, tc := range []struct {
		val  string
		want int
	}{
		{"100ms", 0},
		{"2s", 0},
		{"3s", 2},
		{"0s", 2},
		{"-1s", 2},
		{"abc", 2},
	} {
		var out, errOut bytes.Buffer
		code := cli.Run(context.Background(),
			[]string{"ingest", "--hash-timeout", tc.val},
			strings.NewReader(""), &out, &errOut)
		if code != tc.want {
			t.Fatalf("hash-timeout=%s code=%d want %d (stderr=%q)",
				tc.val, code, tc.want, errOut.String())
		}
		if out.Len() != 0 {
			t.Fatalf("stdout must stay clean, got %q", out.String())
		}
	}
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("cmd/artifact-demo/main.go")
s = p.read_text()
if "HashArtifact" not in s:
    s = s.replace('''	enc := json.NewEncoder(os.Stdout)
	if err := enc.Encode(digest); err != nil {
		return 4
	}
	if err := enc.Encode(rep); err != nil {
		return 4
	}
	return 0''', '''	enc := json.NewEncoder(os.Stdout)
	if err := enc.Encode(digest); err != nil {
		return 4
	}
	if err := enc.Encode(rep); err != nil {
		return 4
	}

	hasher, err := tools.NewHashArtifact(r, config.Default().HashTimeout)
	if err != nil {
		fmt.Fprintln(os.Stderr, "demo: hash tool configuration invalid")
		return 2
	}
	hashed, err := hasher.RunAndReport(ctx, "demo_1", "alpha.txt")
	if err != nil {
		fmt.Fprintln(os.Stderr, "demo: hash failed")
		return 4
	}
	if err := enc.Encode(hashed); err != nil {
		return 4
	}
	final, err := r.ReadReport()
	if err != nil {
		return 4
	}
	if err := enc.Encode(final); err != nil {
		return 4
	}
	return 0''', 1)
    s = s.replace('\t"example.org/auguard/internal/tools"',
                  '\t"example.org/auguard/internal/config"\n\t"example.org/auguard/internal/tools"', 1)
p.write_text(s)
PY

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab07
bash scripts/check.sh > evidence/lab07/check.txt 2>&1
./bin/artifact-demo > evidence/lab07/demo.jsonl 2> evidence/lab07/demo.stderr
echo "demo exit=$?" >> evidence/lab07/demo.stderr
CGO_ENABLED=1 go test -race -count=1 ./internal/tools > evidence/lab07/race-tools.txt 2>&1
go test ./internal/tools -run 'TestHash|TestCappedBuffer|TestBoundedReader|TestParseDigest|TestInjection' -v \
  > evidence/lab07/hash-tests.txt 2>&1
go test ./internal/config -run TestHashTimeout -v > evidence/lab07/config-boundaries.txt 2>&1
if [ -x /usr/bin/sha256sum ]; then
  printf 'lab06 fixture alpha\n' | /usr/bin/sha256sum - > evidence/lab07/reference-digest.txt
fi
cat evidence/lab07/demo.jsonl

git add -A
git commit -m "lab07: add bounded sha256 artifact tool"
git tag lab07
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab07
fi
echo "ЛР7 готова: тег lab07"