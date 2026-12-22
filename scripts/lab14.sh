#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/store/store.go ] || { echo "Сначала ЛР10–13"; exit 1; }
[ -d vendor ] || { echo "Нет vendor/ — сначала ЛР13"; exit 1; }
mkdir -p internal/providers/replay internal/providers/openaicompatible \
         testdata/model-responses evidence/lab14

# --- Новая зависимость (один явный шаг, затем офлайн) ---
GOPROXY=https://proxy.golang.org,direct GOFLAGS= \
  go get github.com/google/jsonschema-go@v0.4.3
go list -mod=mod -m github.com/google/jsonschema-go > evidence/lab14/jsonschema-go-version.txt

cat > internal/providers/model.go <<'EOF'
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
EOF

cat > internal/providers/model_test.go <<'EOF'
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
EOF

cat > internal/providers/replay/replay.go <<'EOF'
package replay

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"

	"example.org/auguard/internal/providers"
)

const maxFixtureLineBytes = 64 * 1024

var (
	ErrUnknownCase     = errors.New("unknown replay case")
	ErrReplayExhausted = errors.New("replay exhausted")
)

type fixtureLine struct {
	Case      string               `json:"case"`
	Responses []providers.Response `json:"responses"`
}

// LoadCases читает JSONL-фикстуру один раз и возвращает отображение
// имя сценария -> очередь записанных ответов. Сеть не используется.
func LoadCases(path string) (map[string][]providers.Response, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("open fixture: %w", err)
	}
	defer f.Close()

	cases := make(map[string][]providers.Response)
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, maxFixtureLineBytes), 1024*1024)
	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		if len(line) > maxFixtureLineBytes {
			return nil, errors.New("fixture line too long")
		}
		var fl fixtureLine
		dec := json.NewDecoder(bytes.NewReader(line))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&fl); err != nil {
			return nil, fmt.Errorf("fixture decode: %w", err)
		}
		var extra any
		if err := dec.Decode(&extra); err != io.EOF {
			return nil, errors.New("fixture line has trailing json")
		}
		if fl.Case == "" {
			return nil, errors.New("fixture case is empty")
		}
		if _, exists := cases[fl.Case]; exists {
			return nil, fmt.Errorf("duplicate case %q", fl.Case)
		}
		cases[fl.Case] = fl.Responses
	}
	if err := scanner.Err(); err != nil {
		return nil, fmt.Errorf("scan fixture: %w", err)
	}
	return cases, nil
}

// Model воспроизводит заранее записанную очередь ответов.
// Он не делает HTTP-запросов и не требует ключа.
type Model struct {
	mu   sync.Mutex
	resp []providers.Response
	idx  int
}

func NewModel(responses []providers.Response) *Model {
	owned := append([]providers.Response(nil), responses...)
	return &Model{resp: owned}
}

func (m *Model) Complete(ctx context.Context, _ providers.Request) (providers.Response, error) {
	if err := ctx.Err(); err != nil {
		return providers.Response{}, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.idx >= len(m.resp) {
		return providers.Response{}, ErrReplayExhausted
	}
	r := m.resp[m.idx]
	m.idx++
	return r, nil
}
EOF

cat > testdata/model-responses/lab14.jsonl <<'EOF'
{"case":"plain","responses":[{"kind":"final","text":"Найдены два события."}]}
{"case":"lookup","responses":[{"kind":"tool_call","text":"","tool_call":{"id":"fx-2","name":"read_artifact","arguments":{"path":"reports/day1.txt"}}}]}
{"case":"refusal","responses":[{"kind":"refusal","text":"Не могу выполнить этот запрос."}]}
{"case":"sequence","responses":[{"kind":"tool_call","text":"","tool_call":{"id":"fx-4","name":"read_artifact","arguments":{"path":"a.txt"}}},{"kind":"tool_call","text":"","tool_call":{"id":"fx-5","name":"hash_artifact","arguments":{"path":"a.txt"}}},{"kind":"final","text":"Готово."}]}
{"case":"empty","responses":[]}
EOF

cat > internal/providers/replay/replay_test.go <<'EOF'
package replay_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"example.org/auguard/internal/providers"
	"example.org/auguard/internal/providers/replay"
)

func fixturePath(t *testing.T) string {
	t.Helper()
	return filepath.Join("..", "..", "..", "testdata", "model-responses", "lab14.jsonl")
}

func TestLoadCasesValid(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	for _, name := range []string{"plain", "lookup", "refusal", "sequence", "empty"} {
		if _, ok := cases[name]; !ok {
			t.Fatalf("missing case %q", name)
		}
	}
}

func TestLoadCasesRejectsUnknownField(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bad.jsonl")
	if err := os.WriteFile(path, []byte(`{"case":"a","responses":[],"extra":1}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := replay.LoadCases(path); err == nil {
		t.Fatal("unknown field must be rejected")
	}
}

func TestLoadCasesRejectsDuplicate(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "dup.jsonl")
	content := `{"case":"a","responses":[{"kind":"final","text":"1"}]}` + "\n" +
		`{"case":"a","responses":[{"kind":"final","text":"2"}]}` + "\n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := replay.LoadCases(path); err == nil {
		t.Fatal("duplicate case must be rejected")
	}
}

func TestReplayReturnsInOrder(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["sequence"])
	ctx := context.Background()
	for i, wantKind := range []string{"tool_call", "tool_call", "final"} {
		got, err := m.Complete(ctx, providers.Request{})
		if err != nil {
			t.Fatalf("step %d: %v", i, err)
		}
		if got.Kind != wantKind {
			t.Fatalf("step %d kind=%s want %s", i, got.Kind, wantKind)
		}
	}
	if _, err := m.Complete(ctx, providers.Request{}); !errors.Is(err, replay.ErrReplayExhausted) {
		t.Fatalf("want exhausted, got %v", err)
	}
}

func TestReplayDeterministic(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	first := replay.NewModel(cases["lookup"])
	second := replay.NewModel(cases["lookup"])
	ctx := context.Background()
	a, err := first.Complete(ctx, providers.Request{})
	if err != nil {
		t.Fatal(err)
	}
	b, err := second.Complete(ctx, providers.Request{})
	if err != nil {
		t.Fatal(err)
	}
	if a.Kind != b.Kind || a.ToolCall.ID != b.ToolCall.ID {
		t.Fatalf("replay not deterministic: %+v vs %+v", a, b)
	}
}

func TestReplayCancelledContext(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["plain"])
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := m.Complete(ctx, providers.Request{}); !errors.Is(err, context.Canceled) {
		t.Fatalf("want canceled, got %v", err)
	}
}

func TestReplayIgnoresAPIKeyEnv(t *testing.T) {
	t.Setenv("AU_GUARD_API_KEY", "SENTINEL_SHOULD_NOT_MATTER")
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["plain"])
	got, err := m.Complete(context.Background(), providers.Request{})
	if err != nil {
		t.Fatal(err)
	}
	if got.Kind != "final" || got.Text != "Найдены два события." {
		t.Fatalf("unexpected response %+v", got)
	}
}

func TestReplayEmptyQueue(t *testing.T) {
	cases, err := replay.LoadCases(fixturePath(t))
	if err != nil {
		t.Fatal(err)
	}
	m := replay.NewModel(cases["empty"])
	if _, err := m.Complete(context.Background(), providers.Request{}); !errors.Is(err, replay.ErrReplayExhausted) {
		t.Fatalf("want exhausted, got %v", err)
	}
}
EOF

cat > internal/providers/openaicompatible/wire.go <<'EOF'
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
EOF

cat > internal/providers/openaicompatible/client.go <<'EOF'
package openaicompatible

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"example.org/auguard/internal/providers"
)

const (
	maxRespBodyBytes = 1 << 20
	maxAttempts      = 2
	defaultBackoff   = 100 * time.Millisecond
)

// Config задаёт параметры адаптера. В тесте допускается внедрённый
// Transport и http-эндпоинт; в продакшене — только https и разрешённые хосты.
type Config struct {
	Endpoint   string
	Model      string
	APIKey     string // в продакшене лучше через файл/переменную
	APIKeyFile string
	AllowHosts []string
	Transport  http.RoundTripper // тестовый шов
	Timeout    time.Duration
	Backoff    time.Duration
}

type Client struct {
	hc       *http.Client
	endpoint string
	model    string
	apiKey   string
	backoff  time.Duration
}

func NewClient(cfg Config) (*Client, error) {
	if cfg.Endpoint == "" {
		return nil, errors.New("endpoint is required")
	}
	u, err := url.Parse(cfg.Endpoint)
	if err != nil {
		return nil, fmt.Errorf("parse endpoint: %w", err)
	}
	if cfg.Transport == nil {
		if u.Scheme != "https" {
			return nil, errors.New("endpoint must use https")
		}
		if len(cfg.AllowHosts) > 0 {
			ok := false
			for _, h := range cfg.AllowHosts {
				if u.Host == h {
					ok = true
					break
				}
			}
			if !ok {
				return nil, fmt.Errorf("host %q is not allowed", u.Host)
			}
		}
	}
	timeout := cfg.Timeout
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	backoff := cfg.Backoff
	if backoff <= 0 {
		backoff = defaultBackoff
	}
	apiKey := cfg.APIKey
	if apiKey == "" {
		apiKey = os.Getenv("AU_GUARD_API_KEY")
	}
	if apiKey == "" && cfg.APIKeyFile != "" {
		data, err := os.ReadFile(cfg.APIKeyFile)
		if err != nil {
			return nil, fmt.Errorf("read api key file: %w", err)
		}
		apiKey = strings.TrimSpace(string(data))
	}
	transport := cfg.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	hc := &http.Client{
		Timeout:   timeout,
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return errors.New("redirects are not allowed")
		},
	}
	return &Client{
		hc:       hc,
		endpoint: cfg.Endpoint,
		model:    cfg.Model,
		apiKey:   apiKey,
		backoff:  backoff,
	}, nil
}

func (c *Client) Complete(ctx context.Context, req providers.Request) (providers.Response, error) {
	wr, err := toWireRequest(c.model, req)
	if err != nil {
		return providers.Response{}, err
	}
	body, err := json.Marshal(wr)
	if err != nil {
		return providers.Response{}, err
	}
	respBody, err := c.doWithRetry(ctx, body)
	if err != nil {
		return providers.Response{}, err
	}
	wresp, err := decodeWireResponse(respBody)
	if err != nil {
		return providers.Response{}, fmt.Errorf("decode wire response: %w", err)
	}
	resp, err := fromWireResponse(wresp)
	if err != nil {
		return providers.Response{}, err
	}
	if err := providers.ValidateResponse(resp); err != nil {
		return providers.Response{}, err
	}
	return resp, nil
}

func (c *Client) doWithRetry(ctx context.Context, body []byte) ([]byte, error) {
	var lastErr error
	for attempt := 0; attempt < maxAttempts; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(c.backoff):
			}
		}
		respBody, retryable, err := c.doOnce(ctx, body)
		if err == nil {
			return respBody, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if !retryable {
			return nil, err
		}
	}
	return nil, lastErr
}

func (c *Client) doOnce(ctx context.Context, body []byte) ([]byte, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, false, err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.apiKey != "" {
		req.Header.Set("Authorization", "Bearer "+c.apiKey)
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, false, ctx.Err()
		}
		return nil, isTemporaryNet(err), err
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxRespBodyBytes))
		return nil, true, fmt.Errorf("http status %d", resp.StatusCode)
	}
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxRespBodyBytes))
		return nil, false, fmt.Errorf("http status %d", resp.StatusCode)
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxRespBodyBytes+1))
	if err != nil {
		return nil, false, err
	}
	if len(raw) > maxRespBodyBytes {
		return nil, false, errors.New("response body too large")
	}
	return raw, false, nil
}

func isTemporaryNet(err error) bool {
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		return true
	}
	return false
}
EOF

cat > internal/providers/openaicompatible/wire_test.go <<'EOF'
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
EOF

cat > internal/providers/openaicompatible/client_test.go <<'EOF'
package openaicompatible_test

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"example.org/auguard/internal/providers"
	"example.org/auguard/internal/providers/openaicompatible"
)

const finalBody = `{"choices":[{"message":{"role":"assistant","content":"Готово"},"finish_reason":"stop"}]}`

func newTestClient(t *testing.T, ts *httptest.Server) *openaicompatible.Client {
	t.Helper()
	cfg := openaicompatible.Config{
		Endpoint:  ts.URL,
		Model:     "test-model",
		APIKey:    "SECRET-TEST-KEY",
		Transport: ts.Client().Transport,
		Timeout:   5 * time.Second,
		Backoff:   time.Millisecond,
	}
	c, err := openaicompatible.NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func simpleRequest() providers.Request {
	return providers.Request{Messages: []providers.Message{{Role: "user", Content: "hi"}}}
}

func TestClientFinalResponse(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	resp, err := c.Complete(context.Background(), simpleRequest())
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "final" || resp.Text != "Готово" {
		t.Fatalf("resp=%+v", resp)
	}
}

func TestClientSendsAuthorizationHeaderNotURL(t *testing.T) {
	var gotAuth string
	var gotURL string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		gotURL = r.URL.String()
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err != nil {
		t.Fatal(err)
	}
	if gotAuth != "Bearer SECRET-TEST-KEY" {
		t.Fatalf("auth header=%q", gotAuth)
	}
	if strings.Contains(gotURL, "SECRET-TEST-KEY") {
		t.Fatal("api key leaked into URL")
	}
}

func TestClientRetriesOn503ThenSucceeds(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := atomic.AddInt32(&calls, 1)
		if n == 1 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	resp, err := c.Complete(context.Background(), simpleRequest())
	if err != nil {
		t.Fatal(err)
	}
	if resp.Kind != "final" {
		t.Fatalf("resp=%+v", resp)
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("calls=%d want 2", got)
	}
}

func TestClientMaxTwoAttemptsOnPersistent503(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 2 {
		t.Fatalf("calls=%d want 2", got)
	}
}

func TestClientNoRetryOn400(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.WriteHeader(http.StatusBadRequest)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("calls=%d want 1", got)
	}
}

func TestClientNoRetryOn401(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("calls=%d want 1", got)
	}
}

func TestClientMalformedBodySingleAttempt(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		w.Write([]byte(`{broken`))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error")
	}
	if got := atomic.LoadInt32(&calls); got != 1 {
		t.Fatalf("calls=%d want 1", got)
	}
}

func TestClientBodyTooLarge(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(finalBody + strings.Repeat("a", 1<<20)))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("want error for oversized body")
	}
}

func TestClientTimeout(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(300 * time.Millisecond)
		w.Write([]byte(finalBody))
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := c.Complete(ctx, simpleRequest()); err == nil {
		t.Fatal("want timeout error")
	}
}

func TestClientNoRedirect(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/elsewhere", http.StatusFound)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	if _, err := c.Complete(context.Background(), simpleRequest()); err == nil {
		t.Fatal("redirect must be rejected")
	}
}

func TestClientDoesNotLeakKeyInError(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
	}))
	defer ts.Close()
	c := newTestClient(t, ts)
	_, err := c.Complete(context.Background(), simpleRequest())
	if err == nil {
		t.Fatal("want error")
	}
	if strings.Contains(err.Error(), "SECRET-TEST-KEY") {
		t.Fatal("error leaked api key")
	}
}

func TestNewClientRejectsHTTPInProduction(t *testing.T) {
	_, err := openaicompatible.NewClient(openaicompatible.Config{
		Endpoint: "http://api.example.com/v1",
	})
	if err == nil {
		t.Fatal("http endpoint must be rejected in production mode")
	}
}

func TestNewClientRejectsUnknownHost(t *testing.T) {
	_, err := openaicompatible.NewClient(openaicompatible.Config{
		Endpoint:   "https://evil.example.com/v1",
		AllowHosts: []string{"api.trusted.example"},
	})
	if err == nil {
		t.Fatal("unknown host must be rejected")
	}
}
EOF

# check.sh: vendoring теперь автоматический, но зафиксируем явно
python3 - <<'PY'
import pathlib
p = pathlib.Path("scripts/check.sh")
s = p.read_text()
if "-mod=vendor" not in s:
    if "export GOFLAGS=" in s:
        s = s.replace("export GOFLAGS=", "export GOFLAGS=-mod=vendor", 1)
    else:
        s = s.replace("export CGO_ENABLED=1", "export CGO_ENABLED=1\nexport GOFLAGS=-mod=vendor", 1)
    p.write_text(s)
print("check.sh vendor flag ensured")
PY

GOFLAGS=-mod=mod go mod tidy
GOFLAGS=-mod=mod go mod vendor
GOFLAGS=-mod=mod go mod verify
gofmt -w internal/providers
bash scripts/check.sh

mkdir -p evidence/lab14
bash scripts/check.sh > evidence/lab14/check.txt 2>&1
go test ./internal/providers/... -v > evidence/lab14/provider-tests.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./internal/providers/... > evidence/lab14/race.txt 2>&1
cat testdata/model-responses/lab14.jsonl > evidence/lab14/fixtures.txt
cat evidence/lab14/jsonschema-go-version.txt

git add -A
git commit -m "lab14: add provider adapters"
git tag lab14
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab14
fi
echo "ЛР14 готова: тег lab14"