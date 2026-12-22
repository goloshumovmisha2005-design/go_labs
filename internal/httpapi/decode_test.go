package httpapi

import (
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
)

const validEventJSON = `{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}`

func TestDecodeEventValid(t *testing.T) {
	ev, err := decodeEvent([]byte(validEventJSON), MaxBodyBytes)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	if ev.ID != "demo_1" || ev.Kind != "auth" || ev.Severity != 2 {
		t.Fatalf("event=%+v", ev)
	}
}

func TestDecodeEventRejectsUnknownField(t *testing.T) {
	raw := `{"id":"a","kind":"auth","severity":1,"message":"m","role":"admin"}`
	if _, err := decodeEvent([]byte(raw), MaxBodyBytes); err == nil {
		t.Fatal("unknown field must be rejected")
	}
}

func TestDecodeEventRejectsTrailingObject(t *testing.T) {
	raw := validEventJSON + validEventJSON
	if _, err := decodeEvent([]byte(raw), MaxBodyBytes); err == nil {
		t.Fatal("two objects must be rejected")
	}
}

func TestDecodeEventAllowsTrailingWhitespace(t *testing.T) {
	if _, err := decodeEvent([]byte(validEventJSON+"\n"), MaxBodyBytes); err != nil {
		t.Fatalf("trailing newline must be allowed: %v", err)
	}
}

func TestDecodeEventValidationIs422Cause(t *testing.T) {
	raw := `{"id":"a","kind":"auth","severity":11,"message":"m"}`
	_, err := decodeEvent([]byte(raw), MaxBodyBytes)
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("want ErrInvalidEvent, got %v", err)
	}
	var fieldErr *events.ValidationError
	if !errors.As(err, &fieldErr) || fieldErr.Field != "severity" {
		t.Fatalf("want severity field, got %v", err)
	}
}

func TestDecodeEventSizeLimit(t *testing.T) {
	prefix := `{"id":"a","kind":"auth","severity":1,"message":"`
	suffix := `"}`
	base := len(prefix) + len(suffix)

	ok := prefix + strings.Repeat("a", int(MaxBodyBytes)-base) + suffix
	if int64(len(ok)) != MaxBodyBytes {
		t.Fatalf("setup len=%d", len(ok))
	}
	if _, err := decodeEvent([]byte(ok), MaxBodyBytes); err != nil {
		t.Fatalf("1 MiB must pass: %v", err)
	}

	bad := prefix + strings.Repeat("a", int(MaxBodyBytes)-base+1) + suffix
	if _, err := decodeEvent([]byte(bad), MaxBodyBytes); !errors.Is(err, errBodyTooLarge) {
		t.Fatalf("want errBodyTooLarge, got %v", err)
	}
}
