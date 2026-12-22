package providers

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
)

// MaxContentBytes ограничивает текст ответа и аргументы инструмента.
// Модельный ответ — недоверенные данные: большой вывод не должен
// бесконтрольно занимать память.
const MaxContentBytes = 64 * 1024

// Message — одно сообщение диалога. Поля повторяют доменный смысл,
// а не формат конкретного провайдера.
type Message struct {
	Role       string     `json:"role"`
	Content    string     `json:"content,omitempty"`
	ToolCallID string     `json:"tool_call_id,omitempty"`
	ToolCalls  []ToolCall `json:"tool_calls,omitempty"`
}

// ToolSpec описывает инструмент, доступный модели.
type ToolSpec struct {
	Name        string          `json:"name"`
	Description string          `json:"description"`
	InputSchema json.RawMessage `json:"input_schema"`
}

// Request — доменный запрос к модели.
type Request struct {
	Messages []Message  `json:"messages"`
	Tools    []ToolSpec `json:"tools,omitempty"`
}

// ToolCall — предложение модели вызвать инструмент.
// Разрешение имени и авторизация выполняются в runtime, не здесь.
type ToolCall struct {
	ID        string          `json:"id"`
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

// Response — доменный ответ модели: ровно один вариант.
type Response struct {
	Kind     string    `json:"kind"`
	Text     string    `json:"text"`
	ToolCall *ToolCall `json:"tool_call,omitempty"`
}

// Model — контракт, от которого зависит приложение.
// Он не раскрывает детали HTTP-провайдера.
type Model interface {
	Complete(context.Context, Request) (Response, error)
}

var ErrInvalidResponse = errors.New("invalid model response")

// ValidateResponse проверяет доменную корректность ответа.
// Синтаксис уже разобран; здесь контролируется смысл и размеры.
func ValidateResponse(r Response) error {
	switch r.Kind {
	case "final", "refusal":
		if r.ToolCall != nil {
			return fmt.Errorf("%w: %s must not carry tool_call", ErrInvalidResponse, r.Kind)
		}
		if len(r.Text) > MaxContentBytes {
			return fmt.Errorf("%w: text exceeds %d bytes", ErrInvalidResponse, MaxContentBytes)
		}
	case "tool_call":
		if r.ToolCall == nil {
			return fmt.Errorf("%w: tool_call requires tool call", ErrInvalidResponse)
		}
		if r.ToolCall.ID == "" {
			return fmt.Errorf("%w: tool call id is empty", ErrInvalidResponse)
		}
		if r.ToolCall.Name == "" {
			return fmt.Errorf("%w: tool call name is empty", ErrInvalidResponse)
		}
		if len(r.ToolCall.Arguments) > MaxContentBytes {
			return fmt.Errorf("%w: arguments exceed %d bytes", ErrInvalidResponse, MaxContentBytes)
		}
		if !json.Valid(r.ToolCall.Arguments) {
			return fmt.Errorf("%w: arguments are not valid json", ErrInvalidResponse)
		}
		var obj map[string]any
		if err := json.Unmarshal(r.ToolCall.Arguments, &obj); err != nil {
			return fmt.Errorf("%w: arguments are not a json object", ErrInvalidResponse)
		}
	default:
		return fmt.Errorf("%w: unknown kind %q", ErrInvalidResponse, r.Kind)
	}
	return nil
}
