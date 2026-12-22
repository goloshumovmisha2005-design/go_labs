package replay_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"example.org/auguard/internal/providers"
	"example.org/auguard/internal/providers/replay"
)

func fixturePath(t *testing.T) string {
	t.Helper()
	return filepath.Join("..", "..", "..", "testdata", "model-responses", "lab14.jsonl")
}

func TestLoadCasesValid(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	for _, name := range []string{"plain", "lookup", "refusal", "sequence", "empty"} {
		if _, ok := cases[name]; !ok {
			t.Fatalf("missing case %q", name)
		}
	}
}

func TestLoadCasesRejectsUnknownField(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bad.jsonl")
	if err := os.WriteFile(path, []byte(`{"case":"a","responses":[],"extra":1}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := replay.LoadCases(path); err == nil {
		t.Fatal("unknown field must be rejected")
	}
}

func TestLoadCasesRejectsDuplicate(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "dup.jsonl")
	content := `{"case":"a","responses":[{"kind":"final","text":"1"}]}` + "\n" +
		`{"case":"a","responses":[{"kind":"final","text":"2"}]}` + "\n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := replay.LoadCases(path); err == nil {
		t.Fatal("duplicate case must be rejected")
	}
}

func TestReplayReturnsInOrder(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["sequence"])
	ctx := context.Background()
	for i, wantKind := range []string{"tool_call", "tool_call", "final"} {
		got, err := m.Complete(ctx, providers.Request{})
		if err != nil {
			t.Fatalf("step %d: %v", i, err)
		}
		if got.Kind != wantKind {
			t.Fatalf("step %d kind=%s want %s", i, got.Kind, wantKind)
		}
	}
	if _, err := m.Complete(ctx, providers.Request{}); !errors.Is(err, replay.ErrReplayExhausted) {
		t.Fatalf("want exhausted, got %v", err)
	}
}

func TestReplayDeterministic(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	first := replay.NewModel(cases["lookup"])
	second := replay.NewModel(cases["lookup"])
	ctx := context.Background()
	a, err := first.Complete(ctx, providers.Request{})
	if err != nil {
		t.Fatal(err)
	}
	b, err := second.Complete(ctx, providers.Request{})
	if err != nil {
		t.Fatal(err)
	}
	if a.Kind != b.Kind || a.ToolCall.ID != b.ToolCall.ID {
		t.Fatalf("replay not deterministic: %+v vs %+v", a, b)
	}
}

func TestReplayCancelledContext(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["plain"])
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := m.Complete(ctx, providers.Request{}); !errors.Is(err, context.Canceled) {
		t.Fatalf("want canceled, got %v", err)
	}
}

func TestReplayIgnoresAPIKeyEnv(t *testing.T) {
	t.Setenv("AU_GUARD_API_KEY", "SENTINEL_SHOULD_NOT_MATTER")
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["plain"])
	got, err := m.Complete(context.Background(), providers.Request{})
	if err != nil {
		t.Fatal(err)
	}
	if got.Kind != "final" || got.Text != "Найдены два события." {
		t.Fatalf("unexpected response %+v", got)
	}
}

func TestReplayEmptyQueue(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["empty"])
	if _, err := m.Complete(context.Background(), providers.Request{}); !errors.Is(err, replay.ErrReplayExhausted) {
		t.Fatalf("want exhausted, got %v", err)
	}
}
