package agent

import (
	"encoding/json"
	"errors"
	"io"
	"sync"
)

const MaxTraceBytes = 256 * 1024

var ErrTraceTooLarge = errors.New("trace size limit exceeded")

// TraceEvent содержит только безопасные поля: идентификаторы, коды,
// размеры и хеш канонических аргументов. Сырые аргументы, prompt,
// содержимое файлов и ключи сюда не попадают.
type TraceEvent struct {
	RunID          string `json:"run_id"`
	Step           int    `json:"step"`
	ModelCase      string `json:"model_case,omitempty"`
	Kind           string `json:"kind"`
	ToolName       string `json:"tool_name,omitempty"`
	ArgsSHA256     string `json:"args_sha256,omitempty"`
	PolicyDecision string `json:"policy_decision,omitempty"`
	EffectID       string `json:"effect_id,omitempty"`
	ResultBytes    int    `json:"result_bytes,omitempty"`
	DurationMS     int64  `json:"duration_ms"`
	ErrorCode      string `json:"error_code,omitempty"`
}

type Trace struct {
	mu      sync.Mutex
	w       io.Writer
	max     int
	written int
	events  []TraceEvent
}

func NewTrace(w io.Writer, max int) *Trace {
	if max <= 0 || max > MaxTraceBytes {
		max = MaxTraceBytes
	}
	return &Trace{w: w, max: max}
}

func (t *Trace) Emit(e TraceEvent) error {
	if t == nil {
		return nil
	}
	line, err := json.Marshal(e)
	if err != nil {
		return err
	}
	line = append(line, '\n')
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.written+len(line) > t.max {
		return ErrTraceTooLarge
	}
	if t.w != nil {
		if _, err := t.w.Write(line); err != nil {
			return err
		}
	}
	t.written += len(line)
	t.events = append(t.events, e)
	return nil
}

func (t *Trace) Events() []TraceEvent {
	if t == nil {
		return nil
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	return append([]TraceEvent(nil), t.events...)
}

func (t *Trace) Bytes() int {
	if t == nil {
		return 0
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.written
}
