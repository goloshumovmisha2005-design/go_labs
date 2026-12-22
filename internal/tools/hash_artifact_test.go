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
