package mcpadapter

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"time"

	"github.com/google/jsonschema-go/jsonschema"

	"example.org/auguard/internal/agent"
	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/observe"
	"example.org/auguard/internal/policy"
	"example.org/auguard/internal/tools"
)

const (
	MaxArgsBytes      = 64 * 1024
	MaxResultBytes    = 64 * 1024
	PolicyResourceURI = "guard://policy"
	toolTimeout       = 3 * time.Second
)

var (
	ErrToolNotAllowed   = errors.New("tool is not exposed")
	ErrDenied           = errors.New("policy denied")
	ErrInvalidArguments = errors.New("invalid tool arguments")
	ErrResourceNotFound = errors.New("resource not found")
	ErrResultTooLarge   = errors.New("result too large")
)

// ToolInfo — публичное описание инструмента для ListTools.
type ToolInfo struct {
	Name        string          `json:"name"`
	Description string          `json:"description"`
	InputSchema json.RawMessage `json:"input_schema"`
}

type toolEntry struct {
	info     ToolInfo
	tool     agent.Tool
	resolved *jsonschema.Resolved
	timeout  time.Duration
	maxRes   int
}

// Backend — единая точка полномочий для MCP.
// Транспорт не решает, что можно вызывать: решает Backend.
type Backend struct {
	entries   map[string]toolEntry
	order     []string
	principal authn.Principal
	trace     *agent.Trace
}

func compile(raw json.RawMessage) (*jsonschema.Resolved, error) {
	var schema jsonschema.Schema
	if err := json.Unmarshal(raw, &schema); err != nil {
		return nil, err
	}
	return schema.Resolve(&jsonschema.ResolveOptions{})
}

// NewBackend регистрирует ровно два read-only инструмента.
// mark_reviewed и любые write-инструменты сюда не попадают.
func NewBackend(
	reader *tools.ArtifactReader,
	hasher *tools.HashArtifact,
	principal authn.Principal,
	trace *agent.Trace,
) (*Backend, error) {
	if reader == nil || hasher == nil {
		return nil, errors.New("backend requires artifact reader and hasher")
	}
	if principal.ActorID == "" {
		return nil, errors.New("backend requires a trusted principal")
	}
	b := &Backend{
		entries:   make(map[string]toolEntry),
		principal: principal,
		trace:     trace,
	}
	for _, t := range []agent.Tool{
		agent.NewReadArtifactTool(reader),
		agent.NewHashArtifactTool(hasher),
	} {
		d := t.Descriptor()
		if d.Class == agent.ClassWrite || d.RequiresApproval {
			return nil, fmt.Errorf("write tool must not be exposed: %s", d.Name)
		}
		resolved, err := compile(d.InputSchema)
		if err != nil {
			return nil, err
		}
		b.entries[d.Name] = toolEntry{
			info: ToolInfo{
				Name:        d.Name,
				Description: d.Name + " (" + d.Class + ", read-only)",
				InputSchema: append(json.RawMessage(nil), d.InputSchema...),
			},
			tool:     t,
			resolved: resolved,
			timeout:  d.Timeout,
			maxRes:   d.MaxResult,
		}
		b.order = append(b.order, d.Name)
	}
	if len(b.entries) != 2 {
		return nil, errors.New("backend must expose exactly two tools")
	}
	return b, nil
}

func (b *Backend) Tools() []ToolInfo {
	out := make([]ToolInfo, 0, len(b.order))
	for _, name := range b.order {
		out = append(out, b.entries[name].info)
	}
	return out
}

func (b *Backend) emit(e agent.TraceEvent) {
	if b.trace != nil {
		_ = b.trace.Emit(e)
	}
}

// strictArgs: размер, ровно один JSON object, schema, без хвоста.
func strictArgs(raw []byte, resolved *jsonschema.Resolved) error {
	if len(raw) == 0 || len(raw) > MaxArgsBytes {
		return ErrInvalidArguments
	}
	if !json.Valid(raw) {
		return ErrInvalidArguments
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var value any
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
	return nil
}

func errorCode(err error) string {
	switch {
	case err == nil:
		return ""
	case errors.Is(err, ErrToolNotAllowed):
		return "tool_not_exposed"
	case errors.Is(err, ErrDenied):
		return "denied"
	case errors.Is(err, ErrInvalidArguments):
		return "invalid_arguments"
	case errors.Is(err, ErrResultTooLarge):
		return "result_too_large"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "canceled"
	default:
		return "tool_error"
	}
}

// CallTool — единственный путь исполнения. Имя проверяется по allowlist,
// полномочия — по доверенному Principal, а не по запросу клиента.
func (b *Backend) CallTool(ctx context.Context, name string, rawArgs json.RawMessage) (json.RawMessage, error) {
	runID := observe.NewID()
	ctx = observe.WithRunID(ctx, runID)
	start := time.Now()

	fail := func(err error, hash string) (json.RawMessage, error) {
		b.emit(agent.TraceEvent{
			RunID: runID, Kind: "mcp_call", ToolName: name, ArgsSHA256: hash,
			PolicyDecision: "deny", DurationMS: time.Since(start).Milliseconds(),
			ErrorCode: errorCode(err),
		})
		return nil, err
	}

	e, ok := b.entries[name]
	if !ok {
		return fail(fmt.Errorf("%w: %s", ErrToolNotAllowed, name), "")
	}
	if !policy.CanInvoke(b.principal, policy.Tool(name)) {
		return fail(ErrDenied, "")
	}
	if err := strictArgs(rawArgs, e.resolved); err != nil {
		return fail(err, "")
	}
	canonical, err := b.canonical(e, rawArgs)
	if err != nil {
		return fail(err, "")
	}
	hash := observe.ArgsHash(name, canonical)

	toolCtx, cancel := context.WithTimeout(ctx, e.timeout)
	defer cancel()
	out, err := e.tool.Execute(toolCtx, b.principal, canonical)
	if err != nil {
		return fail(err, hash)
	}
	if len(out) > e.maxRes || len(out) > MaxResultBytes {
		return fail(ErrResultTooLarge, hash)
	}
	b.emit(agent.TraceEvent{
		RunID: runID, Kind: "mcp_result", ToolName: name, ArgsSHA256: hash,
		PolicyDecision: "allow", ResultBytes: len(out),
		DurationMS: time.Since(start).Milliseconds(),
	})
	return out, nil
}

func (b *Backend) canonical(e toolEntry, raw json.RawMessage) (json.RawMessage, error) {
	if c, ok := e.tool.(agent.Canonicalizer); ok {
		out, err := c.CanonicalArgs(raw)
		if err != nil {
			return nil, ErrInvalidArguments
		}
		return out, nil
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return nil, ErrInvalidArguments
	}
	out, err := json.Marshal(obj)
	if err != nil {
		return nil, ErrInvalidArguments
	}
	return out, nil
}

// ReadResource отдаёт только статическую политику. Никаких файлов и секретов.
func (b *Backend) ReadResource(ctx context.Context, uri string) ([]byte, string, error) {
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	if uri != PolicyResourceURI {
		return nil, "", fmt.Errorf("%w: %s", ErrResourceNotFound, uri)
	}
	doc := map[string]any{
		"version": "1",
		"principal": map[string]string{
			"actor_id": b.principal.ActorID,
			"role":     string(b.principal.Role),
		},
		"tools": b.Tools(),
		"limits": map[string]int{
			"max_args_bytes":   MaxArgsBytes,
			"max_result_bytes": MaxResultBytes,
		},
		"write_tools_exposed":         false,
		"approval_required_for_write": true,
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, "", err
	}
	return append(raw, '\n'), "application/json", nil
}
