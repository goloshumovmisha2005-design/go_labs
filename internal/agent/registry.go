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
