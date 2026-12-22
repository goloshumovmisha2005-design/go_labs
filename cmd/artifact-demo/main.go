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

	"example.org/auguard/internal/config"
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
	return 0
}

func main() { os.Exit(run()) }
