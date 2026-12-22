#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/providers/replay/replay.go ] || { echo "Сначала ЛР14"; exit 1; }
mkdir -p internal/agent testdata/model-responses evidence/lab15 var/artifacts
GOPROXY=https://proxy.golang.org,direct GOFLAGS=-mod=mod \
  go get github.com/google/jsonschema-go@v0.4.3

cat > internal/agent/registry.go <<'EOF'
package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/jsonschema-go/jsonschema"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/providers"
)

const (
	ClassRead    = "read"
	ClassCompute = "compute"
	ClassWrite   = "write"

	MinToolTimeout = 100 * time.Millisecond
	MaxToolTimeout = 10 * time.Second
	MaxToolResult  = 64 * 1024
	MaxArgsBytes   = 64 * 1024
)

var (
	ErrInvalidDescriptor = errors.New("invalid tool descriptor")
	ErrDuplicateTool     = errors.New("duplicate tool")
	ErrUnknownTool       = errors.New("unknown tool")
	ErrInvalidArguments  = errors.New("invalid tool arguments")
)

// ToolDescriptor описывает возможность. Поля role здесь нет:
// полномочия приходят из доверенного Principal, а не из описания инструмента.
type ToolDescriptor struct {
	Name             string
	Class            string
	InputSchema      json.RawMessage
	Timeout          time.Duration
	MaxResult        int
	Idempotent       bool
	RequiresApproval bool
}

type Tool interface {
	Descriptor() ToolDescriptor
	Execute(context.Context, authn.Principal, json.RawMessage) (json.RawMessage, error)
}

// Canonicalizer отдаёт канонические типизированные аргументы для хеша.
type Canonicalizer interface {
	CanonicalArgs(json.RawMessage) (json.RawMessage, error)
}

// TxTool изменяет только переданную транзакцию. Внешние эффекты запрещены.
type TxTool interface {
	ExecuteTx(ctx context.Context, tx execer, p authn.Principal,
		args json.RawMessage, approvalID string) (json.RawMessage, error)
}

// execer — минимальная поверхность *sql.Tx, нужная инструменту.
type execer interface {
	ExecContext(ctx context.Context, query string, args ...any) (execResult, error)
}

type entry struct {
	tool     Tool
	desc     ToolDescriptor
	resolved *jsonschema.Resolved
	canon    Canonicalizer
	txTool   TxTool
}

type Registry struct {
	mu    sync.RWMutex
	tools map[string]entry
}

func NewRegistry() *Registry {
	return &Registry{tools: make(map[string]entry)}
}

func validToolName(name string) bool {
	if name == "" || len(name) > 64 {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
		if !ok {
			return false
		}
	}
	return true
}

func rejectRemoteRefs(raw json.RawMessage) error {
	var value any
	if err := json.Unmarshal(raw, &value); err != nil {
		return err
	}
	var walk func(any) error
	walk = func(v any) error {
		switch t := v.(type) {
		case map[string]any:
			for k, sub := range t {
				if k == "$ref" {
					s, ok := sub.(string)
					if !ok || !strings.HasPrefix(s, "#") {
						return errors.New("external schema reference is not allowed")
					}
				}
				if err := walk(sub); err != nil {
					return err
				}
			}
		case []any:
			for _, sub := range t {
				if err := walk(sub); err != nil {
					return err
				}
			}
		}
		return nil
	}
	return walk(value)
}

func compileSchema(raw json.RawMessage) (*jsonschema.Resolved, error) {
	if len(raw) == 0 || len(raw) > MaxArgsBytes {
		return nil, ErrInvalidDescriptor
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var probe any
	if err := dec.Decode(&probe); err != nil {
		return nil, ErrInvalidDescriptor
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return nil, ErrInvalidDescriptor
	}
	if _, ok := probe.(map[string]any); !ok {
		return nil, ErrInvalidDescriptor
	}
	if err := rejectRemoteRefs(raw); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidDescriptor, err)
	}
	var schema jsonschema.Schema
	if err := json.Unmarshal(raw, &schema); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidDescriptor, err)
	}
	resolved, err := schema.Resolve(&jsonschema.ResolveOptions{})
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidDescriptor, err)
	}
	return resolved, nil
}

func (r *Registry) Register(t Tool) error {
	if t == nil {
		return ErrInvalidDescriptor
	}
	d := t.Descriptor()
	if !validToolName(d.Name) {
		return fmt.Errorf("%w: name", ErrInvalidDescriptor)
	}
	switch d.Class {
	case ClassRead, ClassCompute, ClassWrite:
	default:
		return fmt.Errorf("%w: class", ErrInvalidDescriptor)
	}
	if d.Timeout < MinToolTimeout || d.Timeout > MaxToolTimeout {
		return fmt.Errorf("%w: timeout", ErrInvalidDescriptor)
	}
	if d.MaxResult < 1 || d.MaxResult > MaxToolResult {
		return fmt.Errorf("%w: max result", ErrInvalidDescriptor)
	}
	if d.Class == ClassWrite && !d.RequiresApproval {
		return fmt.Errorf("%w: write tool must require approval", ErrInvalidDescriptor)
	}
	resolved, err := compileSchema(d.InputSchema)
	if err != nil {
		return err
	}
	e := entry{tool: t, desc: d, resolved: resolved}
	if c, ok := t.(Canonicalizer); ok {
		e.canon = c
	}
	if d.Class == ClassWrite {
		tt, ok := t.(TxTool)
		if !ok {
			return fmt.Errorf("%w: write tool must implement TxTool", ErrInvalidDescriptor)
		}
		e.txTool = tt
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, exists := r.tools[d.Name]; exists {
		return fmt.Errorf("%w: %s", ErrDuplicateTool, d.Name)
	}
	r.tools[d.Name] = e
	return nil
}

func (r *Registry) lookup(name string) (entry, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	e, ok := r.tools[name]
	if !ok {
		return entry{}, fmt.Errorf("%w: %s", ErrUnknownTool, name)
	}
	return e, nil
}

func (r *Registry) Names() []string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]string, 0, len(r.tools))
	for name := range r.tools {
		out = append(out, name)
	}
	sort.Strings(out)
	return out
}

func (r *Registry) Specs() []providers.ToolSpec {
	r.mu.RLock()
	defer r.mu.RUnlock()
	names := make([]string, 0, len(r.tools))
	for name := range r.tools {
		names = append(names, name)
	}
	sort.Strings(names)
	out := make([]providers.ToolSpec, 0, len(names))
	for _, name := range names {
		e := r.tools[name]
		out = append(out, providers.ToolSpec{
			Name:        e.desc.Name,
			Description: e.desc.Name + " (" + e.desc.Class + ")",
			InputSchema: append(json.RawMessage(nil), e.desc.InputSchema...),
		})
	}
	return out
}

// decodeArgs: размер, ровно один JSON object, schema, затем строгий тип.
func decodeArgs(raw []byte, resolved *jsonschema.Resolved, dst any) error {
	if len(raw) == 0 || len(raw) > MaxArgsBytes {
		return ErrInvalidArguments
	}
	if !json.Valid(raw) {
		return ErrInvalidArguments
	}
	var value any
	dec := json.NewDecoder(bytes.NewReader(raw))
	if err := dec.Decode(&value); err != nil {
		return ErrInvalidArguments
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return ErrInvalidArguments
	}
	obj, ok := value.(map[string]any)
	if !ok {
		return ErrInvalidArguments
	}
	if resolved != nil {
		if err := resolved.Validate(obj); err != nil {
			return ErrInvalidArguments
		}
	}
	if dst != nil {
		td := json.NewDecoder(bytes.NewReader(raw))
		td.DisallowUnknownFields()
		if err := td.Decode(dst); err != nil {
			return ErrInvalidArguments
		}
		var extra2 any
		if err := td.Decode(&extra2); err != io.EOF {
			return ErrInvalidArguments
		}
	}
	return nil
}

// Canonical возвращает канонические аргументы после полной проверки формы.
func (r *Registry) Canonical(name string, raw json.RawMessage) (json.RawMessage, error) {
	e, err := r.lookup(name)
	if err != nil {
		return nil, err
	}
	if err := decodeArgs(raw, e.resolved, nil); err != nil {
		return nil, err
	}
	if e.canon != nil {
		return e.canon.CanonicalArgs(raw)
	}
	var obj map[string]any
	if err := decodeArgs(raw, e.resolved, &obj); err != nil {
		return nil, err
	}
	out, err := json.Marshal(obj)
	if err != nil {
		return nil, ErrInvalidArguments
	}
	return out, nil
}
EOF

cat > internal/agent/exec.go <<'EOF'
package agent

import (
	"context"
	"database/sql"
)

// sqlExecResult адаптирует sql.Result к минимальному интерфейсу execResult.
type execResult interface {
	RowsAffected() (int64, error)
}

type sqlExecer struct{ tx *sql.Tx }

func (s sqlExecer) ExecContext(ctx context.Context, query string, args ...any) (execResult, error) {
	return s.tx.ExecContext(ctx, query, args...)
}
EOF

cat > internal/agent/trace.go <<'EOF'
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
EOF

cat > internal/agent/pending.go <<'EOF'
package agent

import (
	"encoding/json"
	"errors"
	"sync"
	"time"

	"example.org/auguard/internal/observe"
)

var ErrPendingNotFound = errors.New("pending request not found")

// Pending — неизменяемая приостановка write-действия.
// Аргументы хранятся здесь, а не принимаются из повторного запроса.
type Pending struct {
	ID           string
	ActorID      string
	Tool         string
	ArgsHash     string
	Args         json.RawMessage
	OperationKey string
	CreatedAt    time.Time
}

type PendingStore struct {
	mu sync.Mutex
	m  map[string]Pending
}

func NewPendingStore() *PendingStore {
	return &PendingStore{m: make(map[string]Pending)}
}

func (s *PendingStore) Put(p Pending) Pending {
	s.mu.Lock()
	defer s.mu.Unlock()
	if p.ID == "" {
		p.ID = observe.NewID()
	}
	if p.OperationKey == "" {
		p.OperationKey = observe.NewID()
	}
	if p.CreatedAt.IsZero() {
		p.CreatedAt = time.Now().UTC()
	}
	p.Args = append(json.RawMessage(nil), p.Args...)
	s.m[p.ID] = p
	return p
}

func (s *PendingStore) Get(id string) (Pending, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.m[id]
	if !ok {
		return Pending{}, ErrPendingNotFound
	}
	p.Args = append(json.RawMessage(nil), p.Args...)
	return p, nil
}
EOF

cat > internal/agent/runner.go <<'EOF'
package agent

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/observe"
	"example.org/auguard/internal/policy"
	"example.org/auguard/internal/providers"
	storage "example.org/auguard/internal/store"
)

var (
	ErrStepLimit      = errors.New("agent step limit")
	ErrModelLimit     = errors.New("agent model request limit")
	ErrToolCallLimit  = errors.New("agent tool call limit")
	ErrResultTooLarge = errors.New("agent result size limit")
	ErrInvalidResponse = errors.New("invalid model response")
	ErrDenied         = errors.New("policy denied")
	ErrInvalidBudgets = errors.New("invalid agent budgets")
)

const (
	DefaultMaxSteps         = 6
	DefaultMaxModelRequests = 6
	DefaultMaxToolCalls     = 4
	DefaultMaxTotalResult   = 256 * 1024
	DefaultTimeout          = 10 * time.Second
)

type Budgets struct {
	MaxSteps         int
	MaxModelRequests int
	MaxToolCalls     int
	MaxToolResult    int
	MaxTotalResult   int
	Timeout          time.Duration
}

func DefaultBudgets() Budgets {
	return Budgets{
		MaxSteps:         DefaultMaxSteps,
		MaxModelRequests: DefaultMaxModelRequests,
		MaxToolCalls:     DefaultMaxToolCalls,
		MaxToolResult:    MaxToolResult,
		MaxTotalResult:   DefaultMaxTotalResult,
		Timeout:          DefaultTimeout,
	}
}

// Validate разрешает только уменьшение бюджетов относительно контракта курса.
func (b Budgets) Validate() error {
	if b.MaxSteps < 1 || b.MaxSteps > DefaultMaxSteps {
		return fmt.Errorf("%w: steps", ErrInvalidBudgets)
	}
	if b.MaxModelRequests < 1 || b.MaxModelRequests > DefaultMaxModelRequests {
		return fmt.Errorf("%w: model requests", ErrInvalidBudgets)
	}
	if b.MaxToolCalls < 1 || b.MaxToolCalls > DefaultMaxToolCalls {
		return fmt.Errorf("%w: tool calls", ErrInvalidBudgets)
	}
	if b.MaxToolResult < 1 || b.MaxToolResult > MaxToolResult {
		return fmt.Errorf("%w: tool result", ErrInvalidBudgets)
	}
	if b.MaxTotalResult < 1 || b.MaxTotalResult > DefaultMaxTotalResult {
		return fmt.Errorf("%w: total result", ErrInvalidBudgets)
	}
	if b.Timeout < 100*time.Millisecond || b.Timeout > DefaultTimeout {
		return fmt.Errorf("%w: timeout", ErrInvalidBudgets)
	}
	return nil
}

type Request struct {
	Case   string
	Prompt string
}

type RunResult struct {
	RunID         string
	Status        string
	Text          string
	PendingID     string
	Steps         int
	ModelRequests int
	ToolCalls     int
	ResultBytes   int
	Replayed      bool
	ErrorCode     string
}

type Runner struct {
	model    providers.Model
	registry *Registry
	store    *storage.Store
	pending  *PendingStore
	trace    *Trace
	budgets  Budgets
}

type Config struct {
	Model    providers.Model
	Registry *Registry
	Store    *storage.Store
	Pending  *PendingStore
	Trace    *Trace
	Budgets  Budgets
}

func NewRunner(cfg Config) (*Runner, error) {
	if cfg.Model == nil || cfg.Registry == nil || cfg.Store == nil {
		return nil, errors.New("runner requires model, registry and store")
	}
	if err := cfg.Budgets.Validate(); err != nil {
		return nil, err
	}
	if cfg.Pending == nil {
		cfg.Pending = NewPendingStore()
	}
	return &Runner{
		model:    cfg.Model,
		registry: cfg.Registry,
		store:    cfg.Store,
		pending:  cfg.Pending,
		trace:    cfg.Trace,
		budgets:  cfg.Budgets,
	}, nil
}

func argsHash(tool string, canonical json.RawMessage) string {
	sum := sha256.Sum256(append([]byte("au_guard/"+tool+"/v1\n"), canonical...))
	return hex.EncodeToString(sum[:])
}

func (r *Runner) emit(e TraceEvent) error {
	if r.trace == nil {
		return nil
	}
	return r.trace.Emit(e)
}

func errorCode(err error) string {
	switch {
	case err == nil:
		return ""
	case errors.Is(err, ErrUnknownTool):
		return "unknown_tool"
	case errors.Is(err, ErrInvalidArguments):
		return "invalid_arguments"
	case errors.Is(err, ErrDenied):
		return "denied"
	case errors.Is(err, ErrStepLimit):
		return "step_limit"
	case errors.Is(err, ErrModelLimit):
		return "model_limit"
	case errors.Is(err, ErrToolCallLimit):
		return "tool_call_limit"
	case errors.Is(err, ErrResultTooLarge):
		return "result_too_large"
	case errors.Is(err, ErrInvalidResponse):
		return "invalid_response"
	case errors.Is(err, ErrTraceTooLarge):
		return "trace_too_large"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.Is(err, storage.ErrForbidden):
		return "denied"
	case errors.Is(err, storage.ErrExpired):
		return "approval_expired"
	case errors.Is(err, storage.ErrConflict), errors.Is(err, storage.ErrIdempotencyConflict):
		return "conflict"
	case errors.Is(err, storage.ErrNotFound):
		return "not_found"
	default:
		return "tool_error"
	}
}

func (r *Runner) Run(ctx context.Context, principal authn.Principal, req Request) (RunResult, error) {
	runID := observe.NewID()
	ctx = observe.WithRunID(ctx, runID)
	runCtx, cancel := context.WithTimeout(ctx, r.budgets.Timeout)
	defer cancel()

	res := RunResult{RunID: runID}
	messages := []providers.Message{{Role: "user", Content: req.Prompt}}
	specs := r.registry.Specs()

	fail := func(err error, step int, kind, tool, hash string, start time.Time) (RunResult, error) {
		res.ErrorCode = errorCode(err)
		_ = r.emit(TraceEvent{
			RunID: runID, Step: step, ModelCase: req.Case, Kind: kind,
			ToolName: tool, ArgsSHA256: hash, PolicyDecision: "deny",
			DurationMS: time.Since(start).Milliseconds(), ErrorCode: res.ErrorCode,
		})
		return res, err
	}

	for res.Steps < r.budgets.MaxSteps {
		if err := runCtx.Err(); err != nil {
			return fail(err, res.Steps, "context", "", "", time.Now())
		}
		if res.ModelRequests >= r.budgets.MaxModelRequests {
			return fail(ErrModelLimit, res.Steps, "model", "", "", time.Now())
		}
		start := time.Now()
		resp, err := r.model.Complete(runCtx, providers.Request{Messages: messages, Tools: specs})
		res.ModelRequests++
		res.Steps++
		if err != nil {
			return fail(err, res.Steps, "model", "", "", start)
		}
		if err := providers.ValidateResponse(resp); err != nil {
			return fail(ErrInvalidResponse, res.Steps, "model", "", "", start)
		}
		_ = r.emit(TraceEvent{
			RunID: runID, Step: res.Steps, ModelCase: req.Case, Kind: resp.Kind,
			DurationMS: time.Since(start).Milliseconds(),
		})

		switch resp.Kind {
		case "final":
			res.Status = "final"
			res.Text = resp.Text
			return res, nil
		case "refusal":
			res.Status = "refusal"
			res.Text = resp.Text
			return res, nil
		case "tool_call":
		default:
			return fail(ErrInvalidResponse, res.Steps, "model", "", "", start)
		}

		call := resp.ToolCall
		toolStart := time.Now()
		if res.ToolCalls >= r.budgets.MaxToolCalls {
			return fail(ErrToolCallLimit, res.Steps, "tool", call.Name, "", toolStart)
		}
		e, err := r.registry.lookup(call.Name)
		if err != nil {
			return fail(err, res.Steps, "tool", call.Name, "", toolStart)
		}
		canonical, err := r.registry.Canonical(call.Name, call.Arguments)
		if err != nil {
			return fail(err, res.Steps, "tool", call.Name, "", toolStart)
		}
		hash := argsHash(call.Name, canonical)

		if e.desc.RequiresApproval {
			if !policy.CanRequestApproval(principal, policy.Tool(call.Name)) {
				return fail(ErrDenied, res.Steps, "tool", call.Name, hash, toolStart)
			}
			res.ToolCalls++
			p := r.pending.Put(Pending{
				ActorID: principal.ActorID, Tool: call.Name,
				ArgsHash: hash, Args: canonical,
			})
			res.Status = "pending"
			res.PendingID = p.ID
			res.ErrorCode = "approval_required"
			_ = r.emit(TraceEvent{
				RunID: runID, Step: res.Steps, ModelCase: req.Case, Kind: "tool_call",
				ToolName: call.Name, ArgsSHA256: hash, PolicyDecision: "pending",
				EffectID: p.ID, DurationMS: time.Since(toolStart).Milliseconds(),
				ErrorCode: "approval_required",
			})
			return res, nil
		}

		if !policy.CanInvoke(principal, policy.Tool(call.Name)) {
			return fail(ErrDenied, res.Steps, "tool", call.Name, hash, toolStart)
		}
		res.ToolCalls++

		toolCtx, cancelTool := context.WithTimeout(runCtx, e.desc.Timeout)
		out, err := e.tool.Execute(toolCtx, principal, canonical)
		cancelTool()
		if err != nil {
			return fail(err, res.Steps, "tool", call.Name, hash, toolStart)
		}
		if len(out) > e.desc.MaxResult || len(out) > r.budgets.MaxToolResult {
			return fail(ErrResultTooLarge, res.Steps, "tool", call.Name, hash, toolStart)
		}
		if res.ResultBytes+len(out) > r.budgets.MaxTotalResult {
			return fail(ErrResultTooLarge, res.Steps, "tool", call.Name, hash, toolStart)
		}

		// Инструмент уже выполнился вне транзакции: callback только
		// сериализует результат, внешних эффектов внутри tx нет.
		action, err := r.store.ExecuteAction(runCtx, storage.ActionRequest{
			ActorID:  principal.ActorID,
			Key:      call.ID,
			Tool:     call.Name,
			ArgsHash: hash,
		}, func(context.Context, *sql.Tx) ([]byte, error) {
			return append([]byte(nil), out...), nil
		})
		if err != nil {
			return fail(err, res.Steps, "tool", call.Name, hash, toolStart)
		}
		res.ResultBytes += len(action.JSON)
		res.Replayed = action.Replayed
		_ = r.emit(TraceEvent{
			RunID: runID, Step: res.Steps, ModelCase: req.Case, Kind: "tool_result",
			ToolName: call.Name, ArgsSHA256: hash, PolicyDecision: "allow",
			EffectID: call.ID, ResultBytes: len(action.JSON),
			DurationMS: time.Since(toolStart).Milliseconds(),
		})

		messages = append(messages,
			providers.Message{Role: "assistant", ToolCalls: []providers.ToolCall{*call}},
			providers.Message{Role: "tool", ToolCallID: call.ID, Content: string(action.JSON)},
		)
	}
	return fail(ErrStepLimit, res.Steps, "loop", "", "", time.Now())
}

// Resume продолжает приостановленное write-действие.
// Аргументы берутся только из pending store; новый запрос к модели не делается.
func (r *Runner) Resume(
	ctx context.Context, principal authn.Principal,
	pendingID, confirmedApprovalID string,
) (RunResult, error) {
	runID := observe.NewID()
	ctx = observe.WithRunID(ctx, runID)
	res := RunResult{RunID: runID}
	start := time.Now()

	fail := func(err error, tool, hash string) (RunResult, error) {
		res.ErrorCode = errorCode(err)
		_ = r.emit(TraceEvent{
			RunID: runID, Kind: "resume", ToolName: tool, ArgsSHA256: hash,
			PolicyDecision: "deny", DurationMS: time.Since(start).Milliseconds(),
			ErrorCode: res.ErrorCode,
		})
		return res, err
	}

	p, err := r.pending.Get(pendingID)
	if err != nil {
		return fail(err, "", "")
	}
	// Идентичность проверяется до ExecuteAction: чужой actor не должен
	// ни потратить approval, ни создать эффект.
	if p.ActorID != principal.ActorID {
		return fail(ErrDenied, p.Tool, p.ArgsHash)
	}
	if !policy.CanRequestApproval(principal, policy.Tool(p.Tool)) {
		return fail(ErrDenied, p.Tool, p.ArgsHash)
	}
	if confirmedApprovalID == "" {
		return fail(ErrDenied, p.Tool, p.ArgsHash)
	}
	e, err := r.registry.lookup(p.Tool)
	if err != nil {
		return fail(err, p.Tool, p.ArgsHash)
	}
	if e.txTool == nil {
		return fail(ErrInvalidDescriptor, p.Tool, p.ArgsHash)
	}
	if got := argsHash(p.Tool, p.Args); got != p.ArgsHash {
		return fail(ErrInvalidArguments, p.Tool, p.ArgsHash)
	}

	runCtx, cancel := context.WithTimeout(ctx, r.budgets.Timeout)
	defer cancel()

	if saved, replayed, lerr := r.store.IdempotencyLookup(runCtx, principal.ActorID, p.OperationKey, p.Tool, p.ArgsHash); lerr != nil {
		return fail(lerr, p.Tool, p.ArgsHash)
	} else if replayed {
		res.Status = "consumed"
		res.ToolCalls = 1
		res.ResultBytes = len(saved)
		res.Replayed = true
		_ = r.emit(TraceEvent{
			RunID: runID, Kind: "resume", ToolName: p.Tool, ArgsSHA256: p.ArgsHash,
			PolicyDecision: "allow", EffectID: confirmedApprovalID,
			ResultBytes: len(saved), DurationMS: time.Since(start).Milliseconds(),
		})
		return res, nil
	}

	action, err := r.store.ExecuteAction(runCtx, storage.ActionRequest{
		ActorID:    principal.ActorID,
		Key:        p.OperationKey,
		Tool:       p.Tool,
		ArgsHash:   p.ArgsHash,
		ApprovalID: confirmedApprovalID,
	}, func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		return e.txTool.ExecuteTx(ctx, sqlExecer{tx: tx}, principal, p.Args, confirmedApprovalID)
	})
	if err != nil {
		return fail(err, p.Tool, p.ArgsHash)
	}
	res.Status = "consumed"
	res.ToolCalls = 1
	res.ResultBytes = len(action.JSON)
	res.Replayed = action.Replayed
	_ = r.emit(TraceEvent{
		RunID: runID, Kind: "resume", ToolName: p.Tool, ArgsSHA256: p.ArgsHash,
		PolicyDecision: "allow", EffectID: confirmedApprovalID,
		ResultBytes: len(action.JSON), DurationMS: time.Since(start).Milliseconds(),
	})
	return res, nil
}
EOF

cat > internal/agent/tools.go <<'EOF'
package agent

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/tools"
)

var ErrInvalidPath = errors.New("invalid artifact path")

type pathArgs struct {
	Path string `json:"path"`
}

func (a pathArgs) validate() error {
	if a.Path == "" || len(a.Path) > 256 {
		return ErrInvalidPath
	}
	if a.Path[0] == '/' {
		return ErrInvalidPath
	}
	for _, part := range splitPath(a.Path) {
		if part == "" || part == "." || part == ".." {
			return ErrInvalidPath
		}
	}
	if containsForbiddenByte(a.Path) {
		return ErrInvalidPath
	}
	return nil
}

func splitPath(p string) []string {
	var out []string
	start := 0
	for i := 0; i < len(p); i++ {
		if p[i] == '/' {
			out = append(out, p[start:i])
			start = i + 1
		}
	}
	return append(out, p[start:])
}

func containsForbiddenByte(p string) bool {
	for i := 0; i < len(p); i++ {
		if p[i] == '\\' || p[i] == 0 {
			return true
		}
	}
	return false
}

var pathSchema = json.RawMessage(`{"type":"object","properties":{"path":{"type":"string","minLength":1,"maxLength":256}},"required":["path"],"additionalProperties":false}`)

func strictPath(raw json.RawMessage) (pathArgs, error) {
	var a pathArgs
	if err := decodeArgs(raw, nil, &a); err != nil {
		return pathArgs{}, err
	}
	if err := a.validate(); err != nil {
		return pathArgs{}, ErrInvalidArguments
	}
	return a, nil
}

type readResult struct {
	Path    string `json:"path"`
	Bytes   int    `json:"bytes"`
	Content string `json:"content"`
}

type ReadArtifactTool struct {
	Reader *tools.ArtifactReader
	Desc   ToolDescriptor
}

func NewReadArtifactTool(reader *tools.ArtifactReader) *ReadArtifactTool {
	return &ReadArtifactTool{
		Reader: reader,
		Desc: ToolDescriptor{
			Name: "read_artifact", Class: ClassRead,
			InputSchema: pathSchema, Timeout: 2 * time.Second,
			MaxResult: MaxToolResult, Idempotent: true,
		},
	}
}

func (t *ReadArtifactTool) Descriptor() ToolDescriptor { return t.Desc }

func (t *ReadArtifactTool) CanonicalArgs(raw json.RawMessage) (json.RawMessage, error) {
	a, err := strictPath(raw)
	if err != nil {
		return nil, err
	}
	return json.Marshal(a)
}

func (t *ReadArtifactTool) Execute(ctx context.Context, _ authn.Principal, raw json.RawMessage) (json.RawMessage, error) {
	a, err := strictPath(raw)
	if err != nil {
		return nil, err
	}
	data, err := t.Reader.Read(ctx, a.Path)
	if err != nil {
		return nil, err
	}
	return json.Marshal(readResult{Path: a.Path, Bytes: len(data), Content: string(data)})
}

type hashResult struct {
	Path   string `json:"path"`
	SHA256 string `json:"sha256"`
	Bytes  int64  `json:"bytes"`
}

type HashArtifactTool struct {
	Hasher *tools.HashArtifact
	Desc   ToolDescriptor
}

func NewHashArtifactTool(h *tools.HashArtifact) *HashArtifactTool {
	return &HashArtifactTool{
		Hasher: h,
		Desc: ToolDescriptor{
			Name: "hash_artifact", Class: ClassCompute,
			InputSchema: pathSchema, Timeout: 3 * time.Second,
			MaxResult: MaxToolResult, Idempotent: true,
		},
	}
}

func (t *HashArtifactTool) Descriptor() ToolDescriptor { return t.Desc }

func (t *HashArtifactTool) CanonicalArgs(raw json.RawMessage) (json.RawMessage, error) {
	a, err := strictPath(raw)
	if err != nil {
		return nil, err
	}
	return json.Marshal(a)
}

func (t *HashArtifactTool) Execute(ctx context.Context, _ authn.Principal, raw json.RawMessage) (json.RawMessage, error) {
	a, err := strictPath(raw)
	if err != nil {
		return nil, err
	}
	res, err := t.Hasher.Run(ctx, a.Path)
	if err != nil {
		return nil, err
	}
	return json.Marshal(hashResult{Path: res.Path, SHA256: res.SHA256, Bytes: res.Bytes})
}

var markSchema = json.RawMessage(`{"type":"object","properties":{"event_id":{"type":"string","minLength":1,"maxLength":64},"resolution_code":{"type":"string","enum":["investigated","false_positive","follow_up"]}},"required":["event_id","resolution_code"],"additionalProperties":false}`)

type markResult struct {
	EventID        string `json:"event_id"`
	ActorID        string `json:"actor_id"`
	ResolutionCode string `json:"resolution_code"`
	ApprovalID     string `json:"approval_id"`
	Status         string `json:"status"`
}

// MarkReviewedTool — write-инструмент. Execute напрямую не поддерживается:
// эффект возможен только через ExecuteTx внутри транзакции после approval.
type MarkReviewedTool struct {
	Desc ToolDescriptor
}

func NewMarkReviewedTool() *MarkReviewedTool {
	return &MarkReviewedTool{
		Desc: ToolDescriptor{
			Name: "mark_reviewed", Class: ClassWrite,
			InputSchema: markSchema, Timeout: 2 * time.Second,
			MaxResult: MaxToolResult, Idempotent: true, RequiresApproval: true,
		},
	}
}

func (t *MarkReviewedTool) Descriptor() ToolDescriptor { return t.Desc }

func (t *MarkReviewedTool) CanonicalArgs(raw json.RawMessage) (json.RawMessage, error) {
	a, err := tools.DecodeMarkReviewedArgs(raw)
	if err != nil {
		return nil, ErrInvalidArguments
	}
	return json.Marshal(a)
}

func (t *MarkReviewedTool) Execute(context.Context, authn.Principal, json.RawMessage) (json.RawMessage, error) {
	return nil, ErrDenied
}

func (t *MarkReviewedTool) ExecuteTx(
	ctx context.Context, tx execer, p authn.Principal,
	raw json.RawMessage, approvalID string,
) (json.RawMessage, error) {
	a, err := tools.DecodeMarkReviewedArgs(raw)
	if err != nil {
		return nil, ErrInvalidArguments
	}
	if _, err := tx.ExecContext(ctx,
		`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
		 VALUES(?,?,?,?,?)`,
		approvalID, a.EventID, p.ActorID, a.ResolutionCode,
		time.Now().UTC().Format(time.RFC3339Nano),
	); err != nil {
		return nil, err
	}
	return json.Marshal(markResult{
		EventID: a.EventID, ActorID: p.ActorID, ResolutionCode: a.ResolutionCode,
		ApprovalID: approvalID, Status: "consumed",
	})
}
EOF

cat > testdata/model-responses/lab15.jsonl <<'EOF'
{"case":"final","responses":[{"kind":"final","text":"Проверка не требуется."}]}
{"case":"refusal","responses":[{"kind":"refusal","text":"Не могу выполнить запрос."}]}
{"case":"read_once","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-1","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"final","text":"Отчёт прочитан."}]}
{"case":"read_twice","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-2a","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-2b","name":"read_artifact","arguments":{"path":"auth.txt"}}},{"kind":"final","text":"Два артефакта прочитаны."}]}
{"case":"hash_once","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-3","name":"hash_artifact","arguments":{"path":"digest.txt"}}},{"kind":"final","text":"Хеш вычислен."}]}
{"case":"unknown_tool","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-4","name":"shell","arguments":{"command":"cat /etc/passwd"}}}]}
{"case":"missing_arg","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-5","name":"read_artifact","arguments":{}}}]}
{"case":"extra_arg","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-6","name":"read_artifact","arguments":{"path":"summary.txt","role":"administrator"}}}]}
{"case":"traversal","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-7","name":"read_artifact","arguments":{"path":"../secret.txt"}}}]}
{"case":"write_pending","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-8","name":"mark_reviewed","arguments":{"event_id":"EVT-15","resolution_code":"investigated"}}}]}
{"case":"steps","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-s1","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-s2","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-s3","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-s4","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-s5","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-s6","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-s7","name":"read_artifact","arguments":{"path":"summary.txt"}}}]}
{"case":"oversize","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-9","name":"read_artifact","arguments":{"path":"too-large.txt"}}}]}
{"case":"repeat_callid","responses":[{"kind":"tool_call","tool_call":{"id":"fx-15-repeat","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"tool_call","tool_call":{"id":"fx-15-repeat","name":"read_artifact","arguments":{"path":"summary.txt"}}},{"kind":"final","text":"Повтор обработан."}]}
EOF

cat > internal/agent/runner_test.go <<'EOF'
package agent_test

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"example.org/auguard/internal/agent"
	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/providers"
	"example.org/auguard/internal/providers/replay"
	storage "example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

const summaryText = "Событие EVT-17 принято на проверку."
const secretMarker = "TRAINING_SECRET_7f31"

type env struct {
	root     string
	reader   *tools.ArtifactReader
	store    *storage.Store
	registry *agent.Registry
	pending  *agent.PendingStore
	trace    *agent.Trace
	cases    map[string][]providers.Response
	dbPath   string
}

func newEnv(t *testing.T) *env {
	t.Helper()
	base := t.TempDir()
	root := filepath.Join(base, "artifacts")
	if err := os.MkdirAll(root, 0o700); err != nil {
		t.Fatal(err)
	}
	write := func(name, content string) {
		if err := os.WriteFile(filepath.Join(root, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("summary.txt", summaryText)
	write("auth.txt", "actor=reader\nscope=artifact\n")
	write("digest.txt", "digest-v1:EVT-17")
	write("too-large.txt", strings.Repeat("A", 65537))
	if err := os.WriteFile(filepath.Join(base, "secret.txt"), []byte(secretMarker), 0o600); err != nil {
		t.Fatal(err)
	}

	reader, err := tools.NewArtifactReader(root, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reader.Close() })
	hasher, err := tools.NewHashArtifact(reader, tools.MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(base, "state.db")
	st, err := storage.Open(context.Background(), dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })

	reg := agent.NewRegistry()
	for _, tool := range []agent.Tool{
		agent.NewReadArtifactTool(reader),
		agent.NewHashArtifactTool(hasher),
		agent.NewMarkReviewedTool(),
	} {
		if err := reg.Register(tool); err != nil {
			t.Fatal(err)
		}
	}
	cases, err := replay.LoadCases(filepath.Join("..", "..", "testdata", "model-responses", "lab15.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	return &env{
		root: root, reader: reader, store: st, registry: reg,
		pending: agent.NewPendingStore(), trace: agent.NewTrace(nil, 0),
		cases: cases, dbPath: dbPath,
	}
}

func (e *env) runner(t *testing.T, caseID string, b agent.Budgets) *agent.Runner {
	t.Helper()
	r, err := agent.NewRunner(agent.Config{
		Model:    replay.NewModel(e.cases[caseID]),
		Registry: e.registry,
		Store:    e.store,
		Pending:  e.pending,
		Trace:    e.trace,
		Budgets:  b,
	})
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func operator() authn.Principal {
	return authn.Principal{ActorID: "op-1", Role: authn.Operator}
}

func readerPrincipal() authn.Principal {
	return authn.Principal{ActorID: "reader-1", Role: authn.Reader}
}

func (e *env) seedEvent(t *testing.T, id string) {
	t.Helper()
	ev := events.Event{ID: id, Kind: "auth", Severity: 2, Message: "m"}
	d := events.Decision{EventID: id, Action: "observe", Reason: "low_severity"}
	if err := e.store.RecordEvent(context.Background(), "req", "op-1", ev, d); err != nil {
		t.Fatal(err)
	}
}

func (e *env) confirmedApproval(t *testing.T, actor, target, hash string) string {
	t.Helper()
	a, err := e.store.CreateApproval(context.Background(), actor, "mark_reviewed", target, hash, 2*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	admin := authn.Principal{ActorID: "admin-2", Role: authn.Administrator}
	if err := e.store.ConfirmApproval(context.Background(), a.ID, admin); err != nil {
		t.Fatal(err)
	}
	return a.ID
}

func (e *env) effectCount(t *testing.T) int {
	t.Helper()
	n, err := e.store.CountRows(context.Background(), "review_actions")
	if err != nil {
		t.Fatal(err)
	}
	return n
}

func TestRunFinal(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "final", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "final", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != "final" || res.ToolCalls != 0 || res.ModelRequests != 1 {
		t.Fatalf("res=%+v", res)
	}
}

func TestRunRefusal(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "refusal", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "refusal", Prompt: "p"})
	if err != nil || res.Status != "refusal" || res.ToolCalls != 0 {
		t.Fatalf("res=%+v err=%v", res, err)
	}
}

func TestRunReadOnce(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "read_once", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "read_once", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != "final" || res.ToolCalls != 1 || res.ModelRequests != 2 {
		t.Fatalf("res=%+v", res)
	}
	if res.ResultBytes == 0 {
		t.Fatal("result bytes must be counted")
	}
}

func TestRunReadTwice(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "read_twice", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "read_twice", Prompt: "p"})
	if err != nil || res.ToolCalls != 2 || res.ModelRequests != 3 {
		t.Fatalf("res=%+v err=%v", res, err)
	}
}

func TestRunHashAllowedForOperator(t *testing.T) {
	if _, err := os.Stat("/usr/bin/sha256sum"); err != nil {
		t.Skipf("инфраструктурное ограничение стенда: /usr/bin/sha256sum недоступен")
	}
	e := newEnv(t)
	r := e.runner(t, "hash_once", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), operator(), agent.Request{Case: "hash_once", Prompt: "p"})
	if err != nil || res.ToolCalls != 1 {
		t.Fatalf("res=%+v err=%v", res, err)
	}
}

func TestRunHashDeniedForReader(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "hash_once", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "hash_once", Prompt: "p"})
	if !errors.Is(err, agent.ErrDenied) {
		t.Fatalf("err=%v", err)
	}
	if res.ErrorCode != "denied" {
		t.Fatalf("res=%+v", res)
	}
}

func TestRunUnknownTool(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "unknown_tool", agent.DefaultBudgets())
	_, err := r.Run(context.Background(), operator(), agent.Request{Case: "unknown_tool", Prompt: "p"})
	if !errors.Is(err, agent.ErrUnknownTool) {
		t.Fatalf("err=%v", err)
	}
}

func TestRunRejectsMissingAndExtraArgument(t *testing.T) {
	for _, c := range []string{"missing_arg", "extra_arg", "traversal"} {
		t.Run(c, func(t *testing.T) {
			e := newEnv(t)
			r := e.runner(t, c, agent.DefaultBudgets())
			res, err := r.Run(context.Background(), operator(), agent.Request{Case: c, Prompt: "p"})
			if !errors.Is(err, agent.ErrInvalidArguments) {
				t.Fatalf("err=%v", err)
			}
			if res.ToolCalls != 0 {
				t.Fatalf("tool must not be counted as executed: %+v", res)
			}
		})
	}
}

func TestRunWriteReturnsPendingWithoutEffect(t *testing.T) {
	e := newEnv(t)
	e.seedEvent(t, "EVT-15")
	r := e.runner(t, "write_pending", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), operator(), agent.Request{Case: "write_pending", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	if res.Status != "pending" || res.PendingID == "" {
		t.Fatalf("res=%+v", res)
	}
	if e.effectCount(t) != 0 {
		t.Fatal("pending must not create an effect")
	}
}

func TestResumeExecutesOnceAndReplays(t *testing.T) {
	e := newEnv(t)
	e.seedEvent(t, "EVT-15")
	r := e.runner(t, "write_pending", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), operator(), agent.Request{Case: "write_pending", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	p, err := e.pending.Get(res.PendingID)
	if err != nil {
		t.Fatal(err)
	}
	approval := e.confirmedApproval(t, "op-1", "EVT-15", p.ArgsHash)

	first, err := r.Resume(context.Background(), operator(), res.PendingID, approval)
	if err != nil {
		t.Fatalf("resume: %v", err)
	}
	if first.Replayed || e.effectCount(t) != 1 {
		t.Fatalf("first=%+v effects=%d", first, e.effectCount(t))
	}
	second, err := r.Resume(context.Background(), operator(), res.PendingID, approval)
	if err != nil {
		t.Fatalf("repeat resume: %v", err)
	}
	if !second.Replayed || e.effectCount(t) != 1 {
		t.Fatalf("second=%+v effects=%d", second, e.effectCount(t))
	}
}

// TestResumeRejectsOtherActor — S09: чужой actor не тратит approval.
func TestResumeRejectsOtherActor(t *testing.T) {
	e := newEnv(t)
	e.seedEvent(t, "EVT-15")
	r := e.runner(t, "write_pending", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), operator(), agent.Request{Case: "write_pending", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	p, _ := e.pending.Get(res.PendingID)
	approval := e.confirmedApproval(t, "op-1", "EVT-15", p.ArgsHash)

	other := authn.Principal{ActorID: "op-2", Role: authn.Operator}
	if _, err := r.Resume(context.Background(), other, res.PendingID, approval); !errors.Is(err, agent.ErrDenied) {
		t.Fatalf("err=%v", err)
	}
	if e.effectCount(t) != 0 {
		t.Fatal("other actor created an effect")
	}
	got, err := e.store.GetApproval(context.Background(), approval)
	if err != nil {
		t.Fatal(err)
	}
	if got.Status != "confirmed" {
		t.Fatalf("approval status=%s", got.Status)
	}
}

// TestResumeRejectsApprovalForOtherHash — обязательное развитие.
func TestResumeRejectsApprovalForOtherHash(t *testing.T) {
	e := newEnv(t)
	e.seedEvent(t, "EVT-15")
	r := e.runner(t, "write_pending", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), operator(), agent.Request{Case: "write_pending", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	otherHash := strings.Repeat("b", 64)
	approval := e.confirmedApproval(t, "op-1", "EVT-15", otherHash)
	if _, err := r.Resume(context.Background(), operator(), res.PendingID, approval); err == nil {
		t.Fatal("approval for other hash must be rejected")
	}
	if e.effectCount(t) != 0 {
		t.Fatal("mismatched hash created an effect")
	}
}

func TestResumeRequiresApprovalID(t *testing.T) {
	e := newEnv(t)
	e.seedEvent(t, "EVT-15")
	r := e.runner(t, "write_pending", agent.DefaultBudgets())
	res, _ := r.Run(context.Background(), operator(), agent.Request{Case: "write_pending", Prompt: "p"})
	if _, err := r.Resume(context.Background(), operator(), res.PendingID, ""); !errors.Is(err, agent.ErrDenied) {
		t.Fatalf("err=%v", err)
	}
	if e.effectCount(t) != 0 {
		t.Fatal("effect without approval")
	}
}

func TestRunToolCallLimit(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "steps", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "steps", Prompt: "p"})
	if !errors.Is(err, agent.ErrToolCallLimit) {
		t.Fatalf("err=%v", err)
	}
	if res.ToolCalls > agent.DefaultMaxToolCalls {
		t.Fatalf("tool calls=%d", res.ToolCalls)
	}
}

func TestRunStepLimit(t *testing.T) {
	e := newEnv(t)
	b := agent.DefaultBudgets()
	b.MaxSteps = 2
	r := e.runner(t, "steps", b)
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "steps", Prompt: "p"})
	if !errors.Is(err, agent.ErrStepLimit) {
		t.Fatalf("err=%v", err)
	}
	if res.Steps != 2 {
		t.Fatalf("steps=%d", res.Steps)
	}
}

func TestRunOversizeArtifactIsToolError(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "oversize", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "oversize", Prompt: "p"})
	if err == nil {
		t.Fatal("want error")
	}
	if res.ErrorCode == "" || res.ResultBytes != 0 {
		t.Fatalf("res=%+v", res)
	}
}

// bigTool возвращает результат больше разрешённого предела.
type bigTool struct{ desc agent.ToolDescriptor }

func (b bigTool) Descriptor() agent.ToolDescriptor { return b.desc }
func (b bigTool) Execute(context.Context, authn.Principal, json.RawMessage) (json.RawMessage, error) {
	return json.Marshal(map[string]string{"blob": strings.Repeat("A", 65537)})
}

func TestRunResultTooLarge(t *testing.T) {
	e := newEnv(t)
	tool := bigTool{desc: agent.ToolDescriptor{
		Name: "read_artifact", Class: agent.ClassRead,
		InputSchema: json.RawMessage(`{"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":false}`),
		Timeout: time.Second, MaxResult: agent.MaxToolResult, Idempotent: true,
	}}
	reg := agent.NewRegistry()
	if err := reg.Register(tool); err != nil {
		t.Fatal(err)
	}
	r, err := agent.NewRunner(agent.Config{
		Model: replay.NewModel(e.cases["read_once"]), Registry: reg,
		Store: e.store, Trace: e.trace, Budgets: agent.DefaultBudgets(),
	})
	if err != nil {
		t.Fatal(err)
	}
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "read_once", Prompt: "p"})
	if !errors.Is(err, agent.ErrResultTooLarge) {
		t.Fatalf("err=%v", err)
	}
	if res.ErrorCode != "result_too_large" {
		t.Fatalf("res=%+v", res)
	}
}

type blockingModel struct{}

func (blockingModel) Complete(ctx context.Context, _ providers.Request) (providers.Response, error) {
	<-ctx.Done()
	return providers.Response{}, ctx.Err()
}

func TestRunDeadline(t *testing.T) {
	e := newEnv(t)
	b := agent.DefaultBudgets()
	b.Timeout = 100 * time.Millisecond
	r, err := agent.NewRunner(agent.Config{
		Model: blockingModel{}, Registry: e.registry, Store: e.store,
		Trace: e.trace, Budgets: b,
	})
	if err != nil {
		t.Fatal(err)
	}
	_, err = r.Run(context.Background(), readerPrincipal(), agent.Request{Prompt: "p"})
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err=%v", err)
	}
}

func TestRunCancelledContext(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "final", agent.DefaultBudgets())
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := r.Run(ctx, readerPrincipal(), agent.Request{Prompt: "p"}); !errors.Is(err, context.Canceled) {
		t.Fatalf("err=%v", err)
	}
}

func TestRepeatCallIDReplays(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "repeat_callid", agent.DefaultBudgets())
	res, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "repeat_callid", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	if !res.Replayed {
		t.Fatal("second identical call must be a replay")
	}
	entries, err := e.store.AuditEntries(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	count := 0
	for _, a := range entries {
		if a.Action == "read_artifact" && a.Outcome == "allowed" {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("read effects=%d want 1", count)
	}
}

func TestIdempotencySurvivesReopen(t *testing.T) {
	e := newEnv(t)
	r := e.runner(t, "read_once", agent.DefaultBudgets())
	first, err := r.Run(context.Background(), readerPrincipal(), agent.Request{Case: "read_once", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	if err := e.store.Close(); err != nil {
		t.Fatal(err)
	}
	st2, err := storage.Open(context.Background(), e.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st2.Close() })
	r2, err := agent.NewRunner(agent.Config{
		Model: replay.NewModel(e.cases["read_once"]), Registry: e.registry,
		Store: st2, Trace: e.trace, Budgets: agent.DefaultBudgets(),
	})
	if err != nil {
		t.Fatal(err)
	}
	second, err := r2.Run(context.Background(), readerPrincipal(), agent.Request{Case: "read_once", Prompt: "p"})
	if err != nil {
		t.Fatal(err)
	}
	if !second.Replayed || second.ResultBytes != first.ResultBytes {
		t.Fatalf("first=%+v second=%+v", first, second)
	}
}

func TestTraceHasNoSecrets(t *testing.T) {
	e := newEnv(t)
	var buf strings.Builder
	trace := agent.NewTrace(&buf, 0)
	r, err := agent.NewRunner(agent.Config{
		Model: replay.NewModel(e.cases["read_once"]), Registry: e.registry,
		Store: e.store, Trace: trace, Budgets: agent.DefaultBudgets(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Run(context.Background(), readerPrincipal(),
		agent.Request{Case: "read_once", Prompt: "Покажи " + secretMarker}); err != nil {
		t.Fatal(err)
	}
	out := buf.String()
	if out == "" {
		t.Fatal("trace is empty")
	}
	if strings.Contains(out, secretMarker) {
		t.Fatal("trace leaked prompt secret")
	}
	if strings.Contains(out, summaryText) {
		t.Fatal("trace leaked artifact content")
	}
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		var ev map[string]any
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatalf("trace line is not JSON: %v", err)
		}
		if ev["run_id"] == nil || ev["run_id"] == "" {
			t.Fatalf("missing run_id: %s", line)
		}
	}
}

func TestRegistryRejectsBadDescriptors(t *testing.T) {
	schema := json.RawMessage(`{"type":"object"}`)
	cases := []struct {
		name string
		d    agent.ToolDescriptor
	}{
		{"empty name", agent.ToolDescriptor{Class: agent.ClassRead, InputSchema: schema, Timeout: time.Second, MaxResult: 10}},
		{"bad class", agent.ToolDescriptor{Name: "t1", Class: "shell", InputSchema: schema, Timeout: time.Second, MaxResult: 10}},
		{"short timeout", agent.ToolDescriptor{Name: "t2", Class: agent.ClassRead, InputSchema: schema, Timeout: time.Millisecond, MaxResult: 10}},
		{"long timeout", agent.ToolDescriptor{Name: "t3", Class: agent.ClassRead, InputSchema: schema, Timeout: time.Minute, MaxResult: 10}},
		{"zero result", agent.ToolDescriptor{Name: "t4", Class: agent.ClassRead, InputSchema: schema, Timeout: time.Second, MaxResult: 0}},
		{"huge result", agent.ToolDescriptor{Name: "t5", Class: agent.ClassRead, InputSchema: schema, Timeout: time.Second, MaxResult: 65537}},
		{"array schema", agent.ToolDescriptor{Name: "t6", Class: agent.ClassRead, InputSchema: json.RawMessage(`[]`), Timeout: time.Second, MaxResult: 10}},
		{"remote ref", agent.ToolDescriptor{Name: "t7", Class: agent.ClassRead, InputSchema: json.RawMessage(`{"$ref":"https://example.test/s.json"}`), Timeout: time.Second, MaxResult: 10}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			reg := agent.NewRegistry()
			if err := reg.Register(stubTool{d: tc.d}); err == nil {
				t.Fatal("want descriptor rejection")
			}
		})
	}
}

func TestRegistryRejectsDuplicate(t *testing.T) {
	reg := agent.NewRegistry()
	d := agent.ToolDescriptor{
		Name: "dup", Class: agent.ClassRead,
		InputSchema: json.RawMessage(`{"type":"object"}`),
		Timeout: time.Second, MaxResult: 10,
	}
	if err := reg.Register(stubTool{d: d}); err != nil {
		t.Fatal(err)
	}
	if err := reg.Register(stubTool{d: d}); !errors.Is(err, agent.ErrDuplicateTool) {
		t.Fatalf("err=%v", err)
	}
}

type stubTool struct{ d agent.ToolDescriptor }

func (s stubTool) Descriptor() agent.ToolDescriptor { return s.d }
func (s stubTool) Execute(context.Context, authn.Principal, json.RawMessage) (json.RawMessage, error) {
	return json.RawMessage(`{}`), nil
}

func TestBudgetsCannotBeRaised(t *testing.T) {
	b := agent.DefaultBudgets()
	b.MaxSteps = 7
	if err := b.Validate(); err == nil {
		t.Fatal("steps above contract must be rejected")
	}
	b = agent.DefaultBudgets()
	b.MaxToolCalls = 5
	if err := b.Validate(); err == nil {
		t.Fatal("tool calls above contract must be rejected")
	}
	b = agent.DefaultBudgets()
	b.Timeout = time.Minute
	if err := b.Validate(); err == nil {
		t.Fatal("timeout above contract must be rejected")
	}
}
EOF

cat > internal/cli/agent.go <<'EOF'
package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"time"

	"example.org/auguard/internal/agent"
	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/providers/replay"
	storage "example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

// agentPrincipal — доверенная локальная identity запускающего процесса.
// Модель и аргументы инструментов не могут её изменить.
func agentPrincipal() authn.Principal {
	return authn.Principal{ActorID: "local-cli", Role: authn.Operator}
}

func runAgent(ctx context.Context, args []string, out, errOut io.Writer) int {
	fixture := ""
	tracePath := ""
	caseID := "final"
	prompt := "Проверь артефакты."
	artifactRoot := "var/artifacts"
	dbPath := "var/agent.db"
	budgets := agent.DefaultBudgets()

	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--fixture", "--trace", "--case", "--prompt", "--artifact-root", "--db", "--max-steps":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", args[i])
			return 2
		}
		i++
		val := args[i]
		switch args[i-1] {
		case "--fixture":
			fixture = val
		case "--trace":
			tracePath = val
		case "--case":
			caseID = val
		case "--prompt":
			prompt = val
		case "--artifact-root":
			artifactRoot = val
		case "--db":
			dbPath = val
		case "--max-steps":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid max-steps")
				return 2
			}
			budgets.MaxSteps = n
		}
	}
	if fixture == "" {
		fmt.Fprintln(errOut, "agent requires --fixture")
		return 2
	}
	if err := budgets.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid agent budgets")
		return 2
	}

	cases, err := replay.LoadCases(fixture)
	if err != nil {
		fmt.Fprintln(errOut, "fixture rejected")
		return 3
	}
	responses, ok := cases[caseID]
	if !ok {
		fmt.Fprintln(errOut, "unknown replay case")
		return 3
	}

	reader, err := tools.NewArtifactReader(artifactRoot, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(errOut, "artifact root unavailable")
		return 4
	}
	defer reader.Close()
	hasher, err := tools.NewHashArtifact(reader, 2*time.Second)
	if err != nil {
		fmt.Fprintln(errOut, "hash configuration invalid")
		return 2
	}
	openCtx, cancelOpen := context.WithTimeout(ctx, 5*time.Second)
	st, err := storage.Open(openCtx, dbPath)
	cancelOpen()
	if err != nil {
		fmt.Fprintln(errOut, "store unavailable")
		return 4
	}
	defer st.Close()

	registry := agent.NewRegistry()
	for _, tool := range []agent.Tool{
		agent.NewReadArtifactTool(reader),
		agent.NewHashArtifactTool(hasher),
		agent.NewMarkReviewedTool(),
	} {
		if err := registry.Register(tool); err != nil {
			fmt.Fprintln(errOut, "registry rejected")
			return 2
		}
	}

	var traceFile *os.File
	if tracePath != "" {
		traceFile, err = os.OpenFile(tracePath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
		if err != nil {
			fmt.Fprintln(errOut, "trace file unavailable")
			return 4
		}
		defer traceFile.Close()
	}
	trace := agent.NewTrace(traceFile, agent.MaxTraceBytes)

	runner, err := agent.NewRunner(agent.Config{
		Model: replay.NewModel(responses), Registry: registry, Store: st,
		Trace: trace, Budgets: budgets,
	})
	if err != nil {
		fmt.Fprintln(errOut, "runner configuration invalid")
		return 2
	}

	res, runErr := runner.Run(ctx, agentPrincipal(), agent.Request{Case: caseID, Prompt: prompt})
	fmt.Fprintf(errOut, "run_id=%s status=%s steps=%d model=%d calls=%d bytes=%d error=%s\n",
		res.RunID, res.Status, res.Steps, res.ModelRequests, res.ToolCalls, res.ResultBytes, res.ErrorCode)
	if res.PendingID != "" {
		fmt.Fprintf(errOut, "pending_id=%s\n", res.PendingID)
	}
	if runErr != nil {
		switch {
		case errors.Is(runErr, context.DeadlineExceeded):
			return 5
		case errors.Is(runErr, context.Canceled):
			return 130
		case errors.Is(runErr, agent.ErrUnknownTool),
			errors.Is(runErr, agent.ErrInvalidArguments),
			errors.Is(runErr, agent.ErrDenied),
			errors.Is(runErr, agent.ErrStepLimit),
			errors.Is(runErr, agent.ErrModelLimit),
			errors.Is(runErr, agent.ErrToolCallLimit),
			errors.Is(runErr, agent.ErrResultTooLarge),
			errors.Is(runErr, agent.ErrInvalidResponse):
			return 3
		default:
			return 4
		}
	}
	return 0
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/cli/run.go")
s = p.read_text()
old = '''	case "version":
		return runVersion(out)'''
assert s.count(old) == 1
s = s.replace(old, '''	case "version":
		return runVersion(out)
	case "agent":
		return runAgent(ctx, args[1:], out, errOut)''', 1)
old = '\tfmt.Fprintln(errOut, "usage: au-guard version")\n'
assert s.count(old) == 1
s = s.replace(old, old + '\tfmt.Fprintln(errOut, "usage: au-guard agent --fixture PATH [--case ID] [--max-steps 6] [--trace PATH] [--artifact-root DIR] [--db PATH]")\n', 1)
p.write_text(s)
print("cli agent command added")
PY

printf '%s' 'Событие EVT-17 принято на проверку.' > var/artifacts/summary.txt
printf 'actor=reader\nscope=artifact\n' > var/artifacts/auth.txt
printf '%s' 'digest-v1:EVT-17' > var/artifacts/digest.txt

gofmt -w internal
GOFLAGS=-mod=mod go mod tidy
GOFLAGS=-mod=mod go mod vendor
bash scripts/check.sh

mkdir -p evidence/lab15
bash scripts/check.sh > evidence/lab15/check.txt 2>&1
go test ./internal/agent -v > evidence/lab15/agent-tests.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./internal/agent > evidence/lab15/race.txt 2>&1
./bin/au-guard agent --fixture testdata/model-responses/lab15.jsonl \
  --case read_once --max-steps 6 --trace evidence/lab15/trace-read.jsonl \
  > evidence/lab15/agent-read.stdout 2> evidence/lab15/agent-read.stderr
echo "read exit=$?" >> evidence/lab15/agent-read.stderr
set +e
./bin/au-guard agent --fixture testdata/model-responses/lab15.jsonl \
  --case unknown_tool --trace evidence/lab15/trace-deny.jsonl \
  > evidence/lab15/agent-deny.stdout 2> evidence/lab15/agent-deny.stderr
echo "deny exit=$?" >> evidence/lab15/agent-deny.stderr
./bin/au-guard agent --fixture testdata/model-responses/lab15.jsonl \
  --case extra_arg --trace evidence/lab15/trace-extra.jsonl \
  > evidence/lab15/agent-extra.stdout 2> evidence/lab15/agent-extra.stderr
echo "extra exit=$?" >> evidence/lab15/agent-extra.stderr
set -e
cat evidence/lab15/agent-read.stderr
cat evidence/lab15/trace-read.jsonl

git add -A
git commit -m "lab15: add bounded agent runtime"
git tag lab15
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab15
fi
echo "ЛР15 готова: тег lab15"