package openaicompatible

import (
	"encoding/json"
	"testing"

	"example.org/auguard/internal/providers"
)

func TestToWireRequestMapsMessagesAndTools(t *testing.T) {
	req := providers.Request{
		Messages: []providers.Message{
			{Role: "user", Content: "Прочитай отчёт"},
		},
		Tools: []providers.ToolSpec{
			{
				Name:        "read_artifact",
				Description: "Read one bounded artifact",
				InputSchema: json.RawMessage(`{"type":"object"}`),
			},
		},
	}
	wr, err := toWireRequest("configured-model", req)
	if err != nil {
		t.Fatal(err)
	}
	if wr.Model != "configured-model" {
		t.Fatalf("model=%q", wr.Model)
	}
	if len(wr.Messages) != 1 || wr.Messages[0].Role != "user" || wr.Messages[0].Content != "Прочитай отчёт" {
		t.Fatalf("messages=%+v", wr.Messages)
	}
	if len(wr.Tools) != 1 || wr.Tools[0].Type != "function" || wr.Tools[0].Function.Name != "read_artifact" {
		t.Fatalf("tools=%+v", wr.Tools)
	}
}

func TestFromWireResponseFinal(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{
		Message:      wireMessage{Role: "assistant", Content: "Готово"},
		FinishReason: "stop",
	}}}
	resp, err := fromWireResponse(wr)
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "final" || resp.Text != "Готово" {
		t.Fatalf("resp=%+v", resp)
	}
}

func TestFromWireResponseToolCall(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{
		Message: wireMessage{
			Role: "assistant",
			ToolCalls: []wireToolCall{{
				ID: "call-9", Type: "function",
				Function: wireFunctionCall{Name: "read_artifact", Arguments: json.RawMessage(`{"path":"a.txt"}`)},
			}},
		},
		FinishReason: "tool_calls",
	}}}
	resp, err := fromWireResponse(wr)
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "tool_call" || resp.ToolCall == nil {
		t.Fatalf("resp=%+v", resp)
	}
	if resp.ToolCall.ID != "call-9" || resp.ToolCall.Name != "read_artifact" {
		t.Fatalf("tool call=%+v", resp.ToolCall)
	}
}

func TestFromWireResponseRefusal(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{
		Message:      wireMessage{Role: "assistant", Refusal: "не могу"},
		FinishReason: "stop",
	}}}
	resp, err := fromWireResponse(wr)
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "refusal" || resp.Text != "не могу" {
		t.Fatalf("resp=%+v", resp)
	}
}

func TestFromWireResponseRejectsEmptyChoices(t *testing.T) {
	if _, err := fromWireResponse(wireResponse{}); err == nil {
		t.Fatal("empty choices must be rejected")
	}
}

func TestFromWireResponseRejectsMultipleChoices(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{}, {}}}
	if _, err := fromWireResponse(wr); err == nil {
		t.Fatal("multiple choices must be rejected")
	}
}

func TestFromWireResponseRejectsMultipleToolCalls(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{
		Message: wireMessage{ToolCalls: []wireToolCall{
			{ID: "a", Type: "function"},
			{ID: "b", Type: "function"},
		}},
	}}}
	if _, err := fromWireResponse(wr); err == nil {
		t.Fatal("multiple tool calls must be rejected")
	}
}

func TestFromWireResponseRejectsRefusalWithToolCall(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{
		Message: wireMessage{
			Refusal:   "нет",
			ToolCalls: []wireToolCall{{ID: "a", Type: "function"}},
		},
	}}}
	if _, err := fromWireResponse(wr); err == nil {
		t.Fatal("refusal with tool call must be rejected")
	}
}

func TestFromWireResponseRejectsUnknownFinishReason(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{FinishReason: "banana"}}}
	if _, err := fromWireResponse(wr); err == nil {
		t.Fatal("unknown finish_reason must be rejected")
	}
}

func TestFromWireResponseRejectsBadToolType(t *testing.T) {
	wr := wireResponse{Choices: []wireChoice{{
		Message: wireMessage{ToolCalls: []wireToolCall{{ID: "a", Type: "banana"}}},
	}}}
	if _, err := fromWireResponse(wr); err == nil {
		t.Fatal("bad tool call type must be rejected")
	}
}

func TestDecodeWireResponseRejectsTrailing(t *testing.T) {
	body := []byte(`{"choices":[]}{"choices":[]}`)
	if _, err := decodeWireResponse(body); err == nil {
		t.Fatal("trailing json must be rejected")
	}
}

func TestDecodeWireResponseRejectsUnknownField(t *testing.T) {
	body := []byte(`{"choices":[],"unexpected":1}`)
	if _, err := decodeWireResponse(body); err == nil {
		t.Fatal("unknown field must be rejected")
	}
}
