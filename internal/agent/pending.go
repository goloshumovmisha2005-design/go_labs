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
