#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/pipeline/pool.go ] || { echo "Сначала ЛР4–5"; exit 1; }

# --- пробник возможности os.Root / Root.Rename ---
probe=$(mktemp -d)
trap 'rm -rf -- "$probe"' EXIT
cat > "$probe/go.mod" <<'EOF'
module rootprobe

go 1.21
EOF
cat > "$probe/main.go" <<'EOF'
package main

import (
	"fmt"
	"os"
)

func main() {
	d, err := os.MkdirTemp("", "rootprobe-")
	if err != nil {
		panic(err)
	}
	defer os.RemoveAll(d)
	r, err := os.OpenRoot(d)
	if err != nil {
		panic(err)
	}
	defer r.Close()
	f, err := r.OpenFile("a", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		panic(err)
	}
	if _, err := f.WriteString("x"); err != nil {
		panic(err)
	}
	if err := f.Sync(); err != nil {
		panic(err)
	}
	if err := f.Close(); err != nil {
		panic(err)
	}
	if err := r.Rename("a", "b"); err != nil {
		panic(err)
	}
	fmt.Println("ROOT OK")
}
EOF
if ! (cd "$probe" && env GOENV=off GOTOOLCHAIN=local GOWORK=off GOFLAGS= go run .); then
  echo "ЛР6 требует Go с os.Root и Root.Rename (контракт курса: 1.26.x)."
  echo "Текущий toolchain: $(cat toolchain.txt)"
  exit 1
fi
trap - EXIT
rm -rf -- "$probe"

mkdir -p testdata/artifacts/nested internal/tools cmd/artifact-demo evidence/lab06
printf 'lab06 fixture alpha\n' > testdata/artifacts/alpha.txt
printf 'lab06 fixture beta\n'  > testdata/artifacts/nested/beta.txt

cat > internal/tools/artifacts.go <<'EOF'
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
EOF

cat > internal/tools/artifact_report.go <<'EOF'
package tools

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
)

const reportName = "report.json"
const maxReportBytes int64 = 64 * 1024

var ErrReportFormat = errors.New("invalid report document")

type ArtifactReport struct {
	EventID  string `json:"event_id"`
	Artifact string `json:"artifact"`
	Bytes    int    `json:"bytes"`
	SHA256   string `json:"sha256"`
	Status   string `json:"status"`
}

func (r *ArtifactReader) readReportLocked() (ArtifactReport, error) {
	f, err := r.root.Open(reportName)
	if err != nil {
		return ArtifactReport{}, pathSafeError("open report", err)
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxReportBytes+1))
	if err != nil {
		return ArtifactReport{}, pathSafeError("read report", err)
	}
	if int64(len(raw)) > maxReportBytes {
		return ArtifactReport{}, ErrReportFormat
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var rep ArtifactReport
	if err := dec.Decode(&rep); err != nil {
		return ArtifactReport{}, fmt.Errorf("%w: %v", ErrReportFormat, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return ArtifactReport{}, ErrReportFormat
	}
	return rep, nil
}

func (r *ArtifactReader) writeReportLocked(rep ArtifactReport) error {
	data, err := json.MarshalIndent(rep, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal report: %w", err)
	}
	data = append(data, '\n')

	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return fmt.Errorf("temp report name: %w", err)
	}
	tmp := ".report-" + hex.EncodeToString(raw[:]) + ".tmp"

	f, err := r.root.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return pathSafeError("create temp report", err)
	}
	published := false
	defer func() {
		if !published {
			_ = r.root.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return fmt.Errorf("write report: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("sync report: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close report: %w", err)
	}
	if err := r.root.Rename(tmp, reportName); err != nil {
		return pathSafeError("publish report", err)
	}
	published = true
	return nil
}

// WriteReport публикует отчёт целиком: temp -> Sync -> Close -> Rename.
func (r *ArtifactReader) WriteReport(rep ArtifactReport) error {
	r.reportMu.Lock()
	defer r.reportMu.Unlock()
	return r.writeReportLocked(rep)
}

func (r *ArtifactReader) ReadReport() (ArtifactReport, error) {
	r.reportMu.Lock()
	defer r.reportMu.Unlock()
	return r.readReportLocked()
}

// UpdateReport читает, изменяет и публикует отчёт под одной блокировкой.
func (r *ArtifactReader) UpdateReport(mutate func(*ArtifactReport) error) error {
	r.reportMu.Lock()
	defer r.reportMu.Unlock()
	rep, err := r.readReportLocked()
	if err != nil {
		return err
	}
	if err := mutate(&rep); err != nil {
		return err
	}
	return r.writeReportLocked(rep)
}
EOF

cat > internal/tools/artifacts_test.go <<'EOF'
package tools_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"example.org/auguard/internal/tools"
)

const alphaText = "lab06 fixture alpha\n"

type fixture struct {
	base string
	root string
}

func newFixture(t *testing.T) fixture {
	t.Helper()
	base := t.TempDir()
	root := filepath.Join(base, "root")
	if err := os.MkdirAll(filepath.Join(root, "nested"), 0o700); err != nil {
		t.Fatal(err)
	}
	put := func(rel, content string) {
		if err := os.WriteFile(filepath.Join(root, rel), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	put("alpha.txt", alphaText)
	put("nested/beta.txt", "lab06 fixture beta\n")
	if err := os.WriteFile(filepath.Join(base, "outside.txt"),
		[]byte("outside fixture only"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("alpha.txt", filepath.Join(root, "inside-link.txt")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../outside.txt", filepath.Join(root, "escape-link.txt")); err != nil {
		t.Fatal(err)
	}
	return fixture{base: base, root: root}
}

func newReader(t *testing.T, f fixture) *tools.ArtifactReader {
	t.Helper()
	r, err := tools.NewArtifactReader(f.root, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close() })
	return r
}

func TestReadAlphaExact(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	got, err := r.Read(context.Background(), "alpha.txt")
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(got) != alphaText {
		t.Fatalf("content=%q want %q", got, alphaText)
	}
}

func TestReadNested(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	got, err := r.Read(context.Background(), "nested/beta.txt")
	if err != nil || string(got) != "lab06 fixture beta\n" {
		t.Fatalf("got=%q err=%v", got, err)
	}
}

func TestReadRejectsPaths(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	cases := []string{
		"",
		"../outside.txt",
		"nested/../../outside.txt",
		"..",
		"./alpha.txt",
		"a//b",
		"a\\b",
		"a\x00b",
		filepath.Join(f.base, "outside.txt"),
		strings.Repeat("a", 257),
	}
	for _, name := range cases {
		if _, err := r.Read(context.Background(), name); err == nil {
			t.Fatalf("path %q must be rejected", name)
		}
	}
}

func TestReadMissing(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if _, err := r.Read(context.Background(), "absent.txt"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("want ErrNotExist, got %v", err)
	}
}

func TestReadInsideLinkAllowed(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	got, err := r.Read(context.Background(), "inside-link.txt")
	if err != nil || string(got) != alphaText {
		t.Fatalf("inside link: got=%q err=%v", got, err)
	}
}

func TestReadEscapeLinkRejected(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	got, err := r.Read(context.Background(), "escape-link.txt")
	if err == nil {
		t.Fatalf("escape link must fail, got %q", got)
	}
	if strings.Contains(string(got), "outside fixture only") {
		t.Fatal("outside content leaked")
	}
	if strings.Contains(err.Error(), f.base) {
		t.Fatalf("error leaks root path: %v", err)
	}
}

func TestReadDirectoryRejected(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if _, err := r.Read(context.Background(), "nested"); !errors.Is(err, tools.ErrNotRegular) {
		t.Fatalf("want ErrNotRegular, got %v", err)
	}
}

func TestReadFIFODoesNotHang(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := syscall.Mkfifo(filepath.Join(f.root, "pipe"), 0o600); err != nil {
		t.Fatalf("mkfifo: %v", err)
	}
	done := make(chan error, 1)
	go func() {
		_, err := r.Read(context.Background(), "pipe")
		done <- err
	}()
	select {
	case err := <-done:
		if !errors.Is(err, tools.ErrNotRegular) {
			t.Fatalf("want ErrNotRegular, got %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("FIFO read hung: O_NONBLOCK missing")
	}
}

func TestReadSizeBoundary(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := os.WriteFile(filepath.Join(f.root, "boundary64k.txt"),
		[]byte(strings.Repeat("A", 65536)), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.root, "too-large.txt"),
		[]byte(strings.Repeat("A", 65537)), 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := r.Read(context.Background(), "boundary64k.txt")
	if err != nil || len(got) != 65536 {
		t.Fatalf("65536 must pass: len=%d err=%v", len(got), err)
	}
	if _, err := r.Read(context.Background(), "too-large.txt"); !errors.Is(err, tools.ErrArtifactTooLarge) {
		t.Fatalf("65537 must fail with ErrArtifactTooLarge, got %v", err)
	}
}

func TestDigestMatchesReference(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	d, err := r.Digest(context.Background(), "alpha.txt")
	if err != nil {
		t.Fatal(err)
	}
	const want = "a5063a52898ce0d67a3ebed2dc17398783a76f42143c68a0466c22ef1c3c258b"
	if d.SHA256 != want {
		t.Fatalf("sha256=%s want %s", d.SHA256, want)
	}
	if d.Bytes != len(alphaText) || d.Path != "alpha.txt" {
		t.Fatalf("digest=%+v", d)
	}
	after, err := os.ReadFile(filepath.Join(f.root, "alpha.txt"))
	if err != nil || string(after) != alphaText {
		t.Fatal("Digest must not modify the file")
	}
}

func TestCancelledContext(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := r.Read(ctx, "alpha.txt"); !errors.Is(err, context.Canceled) {
		t.Fatalf("want context.Canceled, got %v", err)
	}
}
EOF

cat > internal/tools/artifact_report_test.go <<'EOF'
package tools_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"example.org/auguard/internal/tools"
)

func goodReport() tools.ArtifactReport {
	return tools.ArtifactReport{
		EventID: "demo_1", Artifact: "alpha.txt", Bytes: 20, SHA256: "", Status: "read",
	}
}

func readReportFile(t *testing.T, f fixture) []byte {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(f.root, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func tempFiles(t *testing.T, f fixture) []string {
	t.Helper()
	entries, err := os.ReadDir(f.root)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".report-") {
			out = append(out, e.Name())
		}
	}
	return out
}

func TestWriteReportParsesAndHasMode0600(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := r.WriteReport(goodReport()); err != nil {
		t.Fatal(err)
	}
	raw := readReportFile(t, f)
	var rep tools.ArtifactReport
	if err := json.Unmarshal(raw, &rep); err != nil {
		t.Fatalf("report is not complete JSON: %v", err)
	}
	if rep.EventID != "demo_1" || rep.Artifact != "alpha.txt" {
		t.Fatalf("report=%+v", rep)
	}
	info, err := os.Stat(filepath.Join(f.root, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	if perm := info.Mode().Perm(); perm&0o077 != 0 {
		t.Fatalf("report mode=%o, group/other must have no access", perm)
	}
	if strings.Contains(string(raw), "lab06 fixture alpha") {
		t.Fatal("report must not contain artifact content")
	}
	if len(tempFiles(t, f)) != 0 {
		t.Fatal("temp file left after successful publish")
	}
}

func TestReportPreservedWhenWriteFails(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := r.WriteReport(goodReport()); err != nil {
		t.Fatal(err)
	}
	before := readReportFile(t, f)

	if err := os.Chmod(f.root, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(f.root, 0o700) })

	bad := goodReport()
	bad.Status = "should-not-appear"
	if err := r.WriteReport(bad); err == nil {
		t.Fatal("write must fail on read-only root")
	}
	after := readReportFile(t, f)
	if string(before) != string(after) {
		t.Fatal("old report was damaged")
	}
	if len(tempFiles(t, f)) != 0 {
		t.Fatalf("temp files left: %v", tempFiles(t, f))
	}
}

func TestTempRemovedWhenRenameFails(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	// report.json как непустой каталог: Rename файла в каталог невозможен.
	dir := filepath.Join(f.root, "report.json")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "keep"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := r.WriteReport(goodReport()); err == nil {
		t.Fatal("rename must fail")
	}
	if left := tempFiles(t, f); len(left) != 0 {
		t.Fatalf("temp files left after failed rename: %v", left)
	}
}

func TestUpdateReportRoundTrip(t *testing.T) {
	f := newFixture(t)
	r := newReader(t, f)
	if err := r.WriteReport(goodReport()); err != nil {
		t.Fatal(err)
	}
	err := r.UpdateReport(func(rep *tools.ArtifactReport) error {
		rep.SHA256 = strings.Repeat("a", 64)
		rep.Status = "hashed"
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	rep, err := r.ReadReport()
	if err != nil {
		t.Fatal(err)
	}
	if rep.Status != "hashed" || rep.SHA256 != strings.Repeat("a", 64) {
		t.Fatalf("report=%+v", rep)
	}
}
EOF

cat > cmd/artifact-demo/main.go <<'EOF'
// Демонстрационный локальный вызов read_artifact.
// Копирует закоммиченные fixtures во временный root и работает только там:
// testdata не изменяется, произвольный путь из события не принимается.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"example.org/auguard/internal/tools"
)

func run() int {
	tmp, err := os.MkdirTemp("", "auguard-artifacts-")
	if err != nil {
		fmt.Fprintln(os.Stderr, "demo: temp dir unavailable")
		return 4
	}
	defer os.RemoveAll(tmp)

	for _, rel := range []string{"alpha.txt", "nested/beta.txt"} {
		data, err := os.ReadFile(filepath.Join("testdata", "artifacts", rel))
		if err != nil {
			fmt.Fprintln(os.Stderr, "demo: fixture unavailable")
			return 4
		}
		dst := filepath.Join(tmp, rel)
		if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
			fmt.Fprintln(os.Stderr, "demo: cannot prepare fixture")
			return 4
		}
		if err := os.WriteFile(dst, data, 0o600); err != nil {
			fmt.Fprintln(os.Stderr, "demo: cannot copy fixture")
			return 4
		}
	}

	r, err := tools.NewArtifactReader(tmp, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(os.Stderr, "demo: cannot open artifact root")
		return 4
	}
	defer r.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	digest, err := r.Digest(ctx, "alpha.txt")
	if err != nil {
		fmt.Fprintln(os.Stderr, "demo: read failed")
		return 4
	}
	if _, err := r.Digest(ctx, "nested/beta.txt"); err != nil {
		fmt.Fprintln(os.Stderr, "demo: nested read failed")
		return 4
	}

	rep := tools.ArtifactReport{
		EventID:  "demo_1",
		Artifact: digest.Path,
		Bytes:    digest.Bytes,
		SHA256:   digest.SHA256,
		Status:   "read",
	}
	if err := r.WriteReport(rep); err != nil {
		fmt.Fprintln(os.Stderr, "demo: report publish failed")
		return 4
	}

	enc := json.NewEncoder(os.Stdout)
	if err := enc.Encode(digest); err != nil {
		return 4
	}
	if err := enc.Encode(rep); err != nil {
		return 4
	}
	return 0
}

func main() { os.Exit(run()) }
EOF

cat > scripts/lab06-experiments.sh <<'EOF'
#!/bin/bash
# Негативный эксперимент ЛР6 выполняется только во временной копии.
set -eu
cd "$(dirname "$0")/.."
src="$PWD"
ev="$src/evidence/lab06"
mkdir -p "$ev"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

mkdir -p "$work/naive"
tar -cf - --exclude=./bin --exclude=./.git --exclude=./evidence . \
  | (cd "$work/naive" && tar -xf -)

python3 - "$work/naive/internal/tools/artifacts.go" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace('\t"os"\n', '\t"os"\n\t"path/filepath"\n', 1)
s = s.replace(
    'f, err := r.root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)',
    'f, err := os.Open(filepath.Join(r.root.Name(), name))', 1)
p.write_text(s)
PY

set +e
(cd "$work/naive" && GOFLAGS= go test ./internal/tools -run TestReadEscapeLinkRejected -count=1) \
  > "$ev/naive-join-escape.txt" 2>&1
echo "naive exit=$?" >> "$ev/naive-join-escape.txt"
set -e

GOFLAGS= go test ./internal/tools -run TestReadEscapeLinkRejected -count=1 \
  > "$ev/root-escape-blocked.txt" 2>&1
echo 'EXPERIMENT OK'
EOF
chmod +x scripts/lab06-experiments.sh

python3 - <<'PY'
import pathlib
p = pathlib.Path("scripts/check.sh")
s = p.read_text()
old = 'CGO_ENABLED=0 go build -trimpath -buildvcs=false -o bin/au-guard ./cmd/au-guard'
new = old + '\nCGO_ENABLED=0 go build -trimpath -buildvcs=false -o bin/artifact-demo ./cmd/artifact-demo'
if old in s and 'artifact-demo' not in s:
    s = s.replace(old, new, 1)
p.write_text(s)
PY

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab06
bash scripts/check.sh > evidence/lab06/check.txt 2>&1
./bin/artifact-demo > evidence/lab06/demo.jsonl 2> evidence/lab06/demo.stderr
CGO_ENABLED=1 go test -race -count=1 ./internal/tools > evidence/lab06/race-tools.txt 2>&1
go test ./internal/tools -run 'TestReadSizeBoundary|TestReadFIFO|TestReadEscapeLink' -v \
  > evidence/lab06/boundaries.txt 2>&1
bash scripts/lab06-experiments.sh > evidence/lab06/experiments.txt 2>&1
cat evidence/lab06/demo.jsonl

git add -A
git commit -m "lab06: add root-confined artifact reader"
git tag lab06
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab06
fi
echo "ЛР6 готова: тег lab06"