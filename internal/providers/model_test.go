package providers_test

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/providers"
)

func TestValidateFinal(t *testing.T) {
	r := providers.Response{Kind: "final", Text: "ok"}
	if err := providers.ValidateResponse(r); err != nil {
		t.Fatalf("final: %v", err)
	}
}

func TestValidateRefusal(t *testing.T) {
	r := providers.Response{Kind: "refusal", Text: "не могу"}
	if err := providers.ValidateResponse(r); err != nil {
		t.Fatalf("refusal: %v", err)
	}
}

func TestValidateToolCall(t *testing.T) {
	r := providers.Response{
		Kind: "tool_call",
		ToolCall: &providers.ToolCall{
			ID:        "call-1",
			Name:      "read_artifact",
			Arguments: json.RawMessage(`{"path":"reports/a.txt"}`),
		},
	}
	if err := providers.ValidateResponse(r); err != nil {
		t.Fatalf("tool_call: %v", err)
	}
}

func TestValidateRejectsUnknownKind(t *testing.T) {
	r := providers.Response{Kind: "banana"}
	if err := providers.ValidateResponse(r); !errors.Is(err, providers.ErrInvalidResponse) {
		t.Fatalf("want ErrInvalidResponse, got %v", err)
	}
}

func TestValidateRejectsFinalWithToolCall(t *testing.T) {
	r := providers.Response{
		Kind: "final",
		Text: "x",
		ToolCall: &providers.ToolCall{
			ID: "call-1", Name: "read_artifact",
			Arguments: json.RawMessage(`{}`),
		},
	}
	if err := providers.ValidateResponse(r); err == nil {
		t.Fatal("final with tool_call must be rejected")
	}
}

func TestValidateRejectsToolCallWithoutCall(t *testing.T) {
	r := providers.Response{Kind: "tool_call"}
	if err := providers.ValidateResponse(r); err == nil {
		t.Fatal("tool_call without call must be rejected")
	}
}

func TestValidateRejectsEmptyIDOrName(t *testing.T) {
	for _, tc := range []providers.ToolCall{
		{ID: "", Name: "read_artifact", Arguments: json.RawMessage(`{}`)},
		{ID: "call-1", Name: "", Arguments: json.RawMessage(`{}`)},
	} {
		r := providers.Response{Kind: "tool_call", ToolCall: &tc}
		if err := providers.ValidateResponse(r); err == nil {
			t.Fatalf("tool call %+v must be rejected", tc)
		}
	}
}

func TestValidateRejectsNonObjectArguments(t *testing.T) {
	for _, args := range []string{`[1,2]`, `"str"`, `123`} {
		r := providers.Response{
			Kind: "tool_call",
			ToolCall: &providers.ToolCall{
				ID: "call-1", Name: "read_artifact",
				Arguments: json.RawMessage(args),
			},
		}
		if err := providers.ValidateResponse(r); err == nil {
			t.Fatalf("arguments %s must be rejected", args)
		}
	}
}

func TestValidateRejectsOversizedText(t *testing.T) {
	r := providers.Response{Kind: "final", Text: strings.Repeat("a", providers.MaxContentBytes+1)}
	if err := providers.ValidateResponse(r); err == nil {
		t.Fatal("oversized text must be rejected")
	}
}

func TestValidateBoundaryText(t *testing.T) {
	r := providers.Response{Kind: "final", Text: strings.Repeat("a", providers.MaxContentBytes)}
	if err := providers.ValidateResponse(r); err != nil {
		t.Fatalf("exact limit must pass: %v", err)
	}
}

func TestValidateRejectsOversizedArguments(t *testing.T) {
	big := `{"k":"` + strings.Repeat("a", providers.MaxContentBytes) + `"}`
	r := providers.Response{
		Kind: "tool_call",
		ToolCall: &providers.ToolCall{
			ID: "call-1", Name: "read_artifact",
			Arguments: json.RawMessage(big),
		},
	}
	if err := providers.ValidateResponse(r); err == nil {
		t.Fatal("oversized arguments must be rejected")
	}
}
