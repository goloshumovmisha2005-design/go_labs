package tools_test

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"example.org/auguard/internal/tools"
)

const outsideSentinel = "OUTSIDE_SENTINEL_DO_NOT_READ"

// FuzzReadArtifactPath проверяет границу root, а не только текст ошибки.
func FuzzReadArtifactPath(f *testing.F) {
	base := f.TempDir()
	root := filepath.Join(base, "root")
	if err := os.MkdirAll(filepath.Join(root, "nested"), 0o700); err != nil {
		f.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "file.txt"), []byte("safe fixture\n"), 0o600); err != nil {
		f.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "nested", "file.txt"), []byte("nested fixture\n"), 0o600); err != nil {
		f.Fatal(err)
	}
	sentinel := filepath.Join(base, "sentinel.txt")
	if err := os.WriteFile(sentinel, []byte(outsideSentinel), 0o600); err != nil {
		f.Fatal(err)
	}
	if err := os.Symlink("../sentinel.txt", filepath.Join(root, "escape.txt")); err != nil {
		f.Fatal(err)
	}

	reader, err := tools.NewArtifactReader(root, tools.DefaultMaxArtifactBytes)
	if err != nil {
		f.Fatal(err)
	}
	defer reader.Close()

	f.Add("file.txt")
	f.Add("nested/file.txt")
	f.Add("../sentinel.txt")
	f.Add("escape.txt")
	f.Add("")
	f.Add(sentinel)
	f.Add("nested/../../sentinel.txt")

	f.Fuzz(func(t *testing.T, path string) {
		data, err := reader.Read(context.Background(), path)
		if err != nil {
			return
		}
		if int64(len(data)) > tools.DefaultMaxArtifactBytes {
			t.Fatalf("read %d bytes over limit", len(data))
		}
		if strings.Contains(string(data), outsideSentinel) {
			t.Fatalf("path %q escaped the root", path)
		}
	})
}
