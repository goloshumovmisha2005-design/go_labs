package openaicompatible

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"example.org/auguard/internal/providers"
)

// Wire-типы описывают подвыборку Chat Completions-подобного формата.
// Они не используются за пределами адаптера.

type wireMessage struct {
	Role       string         `json:"role"`
	Content    string         `json:"content,omitempty"`
	Refusal    string         `json:"refusal,omitempty"`
	ToolCallID string         `json:"tool_call_id,omitempty"`
	ToolCalls  []wireToolCall `json:"tool_calls,omitempty"`
}

type wireToolCall struct {
	ID       string           `json:"id"`
	Type     string           `json:"type"`
	Function wireFunctionCall `json:"function"`
}

type wireFunctionCall struct {
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

type wireRequest struct {
	Model    string        `json:"model"`
	Messages []wireMessage `json:"messages"`
	Tools    []wireTool    `json:"tools,omitempty"`
}

type wireTool struct {
	Type     string       `json:"type"`
	Function wireFunction `json:"function"`
}

type wireFunction struct {
	Name        string          `json:"name"`
	Description string          `json:"description"`
	Parameters  json.RawMessage `json:"parameters"`
}

type wireResponse struct {
	Choices []wireChoice `json:"choices"`
}

type wireChoice struct {
	Message      wireMessage `json:"message"`
	FinishReason string      `json:"finish_reason"`
}

func toWireRequest(model string, req providers.Request) (wireRequest, error) {
	wr := wireRequest{Model: model}
	for _, m := range req.Messages {
		wm := wireMessage{Role: m.Role, Content: m.Content, ToolCallID: m.ToolCallID}
		for _, tc := range m.ToolCalls {
			wm.ToolCalls = append(wm.ToolCalls, wireToolCall{
				ID:   tc.ID,
				Type: "function",
				Function: wireFunctionCall{
					Name:      tc.Name,
					Arguments: tc.Arguments,
				},
			})
		}
		wr.Messages = append(wr.Messages, wm)
	}
	for _, tool := range req.Tools {
		wr.Tools = append(wr.Tools, wireTool{
			Type: "function",
			Function: wireFunction{
				Name:        tool.Name,
				Description: tool.Description,
				Parameters:  tool.InputSchema,
			},
		})
	}
	return wr, nil
}

func fromWireResponse(wr wireResponse) (providers.Response, error) {
	if len(wr.Choices) == 0 {
		return providers.Response{}, errors.New("wire response has no choices")
	}
	if len(wr.Choices) > 1 {
		return providers.Response{}, errors.New("wire response has multiple choices")
	}
	choice := wr.Choices[0]
	switch choice.FinishReason {
	case "", "stop", "tool_calls":
	default:
		return providers.Response{}, fmt.Errorf("unknown finish_reason %q", choice.FinishReason)
	}
	msg := choice.Message

	if msg.Refusal != "" {
		if len(msg.ToolCalls) > 0 {
			return providers.Response{}, errors.New("refusal with tool calls")
		}
		return providers.Response{Kind: "refusal", Text: msg.Refusal}, nil
	}

	if len(msg.ToolCalls) > 1 {
		return providers.Response{}, errors.New("more than one tool call")
	}
	if len(msg.ToolCalls) == 1 {
		tc := msg.ToolCalls[0]
		if tc.Type != "function" {
			return providers.Response{}, fmt.Errorf("unsupported tool call type %q", tc.Type)
		}
		return providers.Response{
			Kind: "tool_call",
			ToolCall: &providers.ToolCall{
				ID:        tc.ID,
				Name:      tc.Function.Name,
				Arguments: tc.Function.Arguments,
			},
		}, nil
	}

	return providers.Response{Kind: "final", Text: msg.Content}, nil
}

// decodeWireResponse строго разбирает один JSON-объект ответа.
func decodeWireResponse(body []byte) (wireResponse, error) {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	var wr wireResponse
	if err := dec.Decode(&wr); err != nil {
		return wireResponse{}, err
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return wireResponse{}, errors.New("expected one JSON value")
	}
	return wr, nil
}
