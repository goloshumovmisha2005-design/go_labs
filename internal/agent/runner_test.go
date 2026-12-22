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
		Timeout:     time.Second, MaxResult: agent.MaxToolResult, Idempotent: true,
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
		Timeout:     time.Second, MaxResult: 10,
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
