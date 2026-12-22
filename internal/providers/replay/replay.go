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
