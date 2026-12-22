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
	ErrStepLimit       = errors.New("agent step limit")
	ErrModelLimit      = errors.New("agent model request limit")
	ErrToolCallLimit   = errors.New("agent tool call limit")
	ErrResultTooLarge  = errors.New("agent result size limit")
	ErrInvalidResponse = errors.New("invalid model response")
	ErrDenied          = errors.New("policy denied")
	ErrInvalidBudgets  = errors.New("invalid agent budgets")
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
