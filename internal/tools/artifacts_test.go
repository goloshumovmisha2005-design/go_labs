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
