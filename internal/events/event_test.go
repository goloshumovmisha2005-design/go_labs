package events_test

import (
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
)

func validEvent() events.Event {
	return events.Event{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"}
}

func TestMessageLimit(t *testing.T) {
	e := validEvent()
	e.Message = strings.Repeat("a", 4096)
	if err := e.Validate(); err != nil {
		t.Fatalf("4096 bytes must be valid: %v", err)
	}
	e.Message += "a"
	err := e.Validate()
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("want invalid event, got %v", err)
	}
	var fieldErr *events.ValidationError
	if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
		t.Fatalf("want message field error, got %v", err)
	}
}

func TestValidateBoundaries(t *testing.T) {
	cases := []struct {
		name    string
		mutate  func(*events.Event)
		wantErr bool
		field   string
	}{
		{"id empty", func(e *events.Event) { e.ID = "" }, true, "id"},
		{"id 64", func(e *events.Event) { e.ID = strings.Repeat("a", 64) }, false, ""},
		{"id 65", func(e *events.Event) { e.ID = strings.Repeat("a", 65) }, true, "id"},
		{"id space", func(e *events.Event) { e.ID = "bad id" }, true, "id"},
		{"id cyrillic", func(e *events.Event) { e.ID = "буква" }, true, "id"},
		{"kind auth", func(e *events.Event) { e.Kind = "auth" }, false, ""},
		{"kind file", func(e *events.Event) { e.Kind = "file" }, false, ""},
		{"kind process", func(e *events.Event) { e.Kind = "process" }, false, ""},
		{"kind unknown", func(e *events.Event) { e.Kind = "network" }, true, "kind"},
		{"severity 0", func(e *events.Event) { e.Severity = 0 }, false, ""},
		{"severity 10", func(e *events.Event) { e.Severity = 10 }, false, ""},
		{"severity -1", func(e *events.Event) { e.Severity = -1 }, true, "severity"},
		{"severity 11", func(e *events.Event) { e.Severity = 11 }, true, "severity"},
		{"message 4096 ascii", func(e *events.Event) { e.Message = strings.Repeat("a", 4096) }, false, ""},
		{"message 4097 ascii", func(e *events.Event) { e.Message = strings.Repeat("a", 4097) }, true, "message"},
		{"message 2048 cyr", func(e *events.Event) { e.Message = strings.Repeat("я", 2048) }, false, ""},
		{"message 2049 cyr", func(e *events.Event) { e.Message = strings.Repeat("я", 2049) }, true, "message"},
		{"message bad utf8", func(e *events.Event) { e.Message = string([]byte{0xff, 0xfe}) }, true, "message"},
		{"artifact empty", func(e *events.Event) { e.Artifact = "" }, false, ""},
		{"artifact nested", func(e *events.Event) { e.Artifact = "reports/a.json" }, false, ""},
		{"artifact 256", func(e *events.Event) { e.Artifact = strings.Repeat("a", 256) }, false, ""},
		{"artifact 257", func(e *events.Event) { e.Artifact = strings.Repeat("a", 257) }, true, "artifact"},
		{"artifact absolute", func(e *events.Event) { e.Artifact = "/tmp/a" }, true, "artifact"},
		{"artifact dotdot", func(e *events.Event) { e.Artifact = ".." }, true, "artifact"},
		{"artifact leading dotdot", func(e *events.Event) { e.Artifact = "../a" }, true, "artifact"},
		{"artifact inner dotdot", func(e *events.Event) { e.Artifact = "a/../b" }, true, "artifact"},
		{"artifact backslash", func(e *events.Event) { e.Artifact = "a\\b" }, true, "artifact"},
		{"artifact null byte", func(e *events.Event) { e.Artifact = "a\x00b" }, true, "artifact"},
		{"artifact a..b ok", func(e *events.Event) { e.Artifact = "a..b" }, false, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := validEvent()
			tc.mutate(&e)
			err := e.Validate()
			if !tc.wantErr {
				if err != nil {
					t.Fatalf("want valid, got %v", err)
				}
				return
			}
			if !errors.Is(err, events.ErrInvalidEvent) {
				t.Fatalf("want ErrInvalidEvent, got %v", err)
			}
			var fe *events.ValidationError
			if !errors.As(err, &fe) || fe.Field != tc.field {
				t.Fatalf("want field %q, got %v", tc.field, err)
			}
		})
	}
}

func TestErrorDoesNotLeakMessage(t *testing.T) {
	e := validEvent()
	e.Message = "PRIVATE_TEST_MARKER"
	e.Severity = 99
	err := e.Validate()
	if err == nil {
		t.Fatal("want invalid event")
	}
	if strings.Contains(err.Error(), "PRIVATE_TEST_MARKER") {
		t.Fatal("error must not contain message payload")
	}
}
