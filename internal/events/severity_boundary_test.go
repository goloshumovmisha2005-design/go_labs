package events_test

import (
	"context"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func TestSeveritySixSevenBoundary(t *testing.T) {
	for _, tc := range []struct {
		sev    int
		action string
	}{
		{6, "observe"},
		{7, "review"},
	} {
		e := events.Event{ID: "b", Kind: "auth", Severity: tc.sev, Message: "m"}
		d, err := pipeline.RuleHandler{}.Handle(context.Background(), e)
		if err != nil {
			t.Fatalf("sev %d: %v", tc.sev, err)
		}
		if d.Action != tc.action {
			t.Fatalf("sev %d: action=%s want %s", tc.sev, d.Action, tc.action)
		}
	}
}
