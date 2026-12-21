package pipeline_test

import (
	"context"
	"errors"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func TestRuleHandlerDecisions(t *testing.T) {
	cases := []struct {
		name       string
		severity   int
		wantAction string
		wantReason string
	}{
		{"severity 2", 2, "observe", "low_severity"},
		{"severity 6", 6, "observe", "low_severity"},
		{"severity 7", 7, "review", "high_severity"},
		{"severity 9", 9, "review", "high_severity"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := events.Event{ID: "demo_1", Kind: "auth", Severity: tc.severity, Message: "fixture"}
			d, err := pipeline.RuleHandler{}.Handle(context.Background(), e)
			if err != nil {
				t.Fatalf("handle: %v", err)
			}
			if d.EventID != e.ID {
				t.Fatalf("event id: got %q want %q", d.EventID, e.ID)
			}
			if d.Action != tc.wantAction || d.Reason != tc.wantReason {
				t.Fatalf("got (%q,%q) want (%q,%q)", d.Action, d.Reason, tc.wantAction, tc.wantReason)
			}
		})
	}
}

func TestRuleHandlerRejectsInvalidSeverity(t *testing.T) {
	e := events.Event{ID: "demo_1", Kind: "auth", Severity: 99, Message: "fixture"}
	d, err := pipeline.RuleHandler{}.Handle(context.Background(), e)
	if err == nil {
		t.Fatal("want error")
	}
	if (d != events.Decision{}) {
		t.Fatalf("want zero decision, got %+v", d)
	}
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("want ErrInvalidEvent, got %v", err)
	}
	var fe *events.ValidationError
	if !errors.As(err, &fe) || fe.Field != "severity" {
		t.Fatalf("want severity field, got %v", err)
	}
}

func TestRuleHandlerCancelledContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	e := events.Event{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"}
	d, err := pipeline.RuleHandler{}.Handle(ctx, e)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("want context.Canceled, got %v", err)
	}
	if (d != events.Decision{}) {
		t.Fatalf("want zero decision, got %+v", d)
	}
}
