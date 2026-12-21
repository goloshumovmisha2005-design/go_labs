package main

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

type testHandler struct{}

func (testHandler) Handle(ctx context.Context, e events.Event) (events.Decision, error) {
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "test_rule"}, nil
}

func TestProcessUsesInjectedHandler(t *testing.T) {
	src := pipeline.NewSliceSource([]events.Event{
		{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"},
	})
	var buf bytes.Buffer
	if err := process(context.Background(), src, testHandler{}, &buf); err != nil {
		t.Fatalf("process: %v", err)
	}
	if !strings.Contains(buf.String(), `"reason":"test_rule"`) {
		t.Fatalf("want test_rule in output, got %q", buf.String())
	}
}

func TestProcessEmptySource(t *testing.T) {
	src := pipeline.NewSliceSource(nil)
	var buf bytes.Buffer
	if err := process(context.Background(), src, testHandler{}, &buf); err != nil {
		t.Fatalf("process: %v", err)
	}
	if buf.Len() != 0 {
		t.Fatalf("want empty output, got %q", buf.String())
	}
}
