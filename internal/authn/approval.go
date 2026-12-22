package authn

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"sync"
	"time"
)

var (
	ErrApprovalNotFound  = errors.New("approval not found")
	ErrApprovalExpired   = errors.New("approval expired")
	ErrApprovalConflict  = errors.New("approval conflict")
	ErrApprovalForbidden = errors.New("approval forbidden")
)

type Approval struct {
	ID          string
	ActorID     string
	ConfirmerID string
	Tool        string
	TargetID    string
	ArgsHash    string
	Status      string
	CreatedAt   time.Time
	ExpiresAt   time.Time
	ConfirmedAt time.Time
	ConsumedAt  time.Time
}

type ApprovalStore struct {
	mu  sync.Mutex
	m   map[string]*Approval
	now func() time.Time
}

func NewApprovalStore() *ApprovalStore {
	return &ApprovalStore{m: make(map[string]*Approval), now: time.Now}
}

func newID() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return hex.EncodeToString(make([]byte, 16))
	}
	return hex.EncodeToString(raw)
}

func (s *ApprovalStore) Create(actorID, tool, targetID, argsHash string, ttl time.Duration) (Approval, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	a := &Approval{
		ID:        newID(),
		ActorID:   actorID,
		Tool:      tool,
		TargetID:  targetID,
		ArgsHash:  argsHash,
		Status:    "pending",
		CreatedAt: now,
		ExpiresAt: now.Add(ttl),
	}
	s.m[a.ID] = a
	return *a, nil
}

func (s *ApprovalStore) Confirm(id string, confirmer Principal) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	a, ok := s.m[id]
	if !ok {
		return ErrApprovalNotFound
	}
	if a.Status == "expired" || s.now().After(a.ExpiresAt) {
		a.Status = "expired"
		return ErrApprovalExpired
	}
	if a.Status != "pending" {
		return ErrApprovalConflict
	}
	if confirmer.Role != Administrator || confirmer.ActorID == a.ActorID {
		return ErrApprovalForbidden
	}
	a.Status = "confirmed"
	a.ConfirmerID = confirmer.ActorID
	a.ConfirmedAt = s.now()
	return nil
}

func (s *ApprovalStore) Consume(id string, actor Principal, tool, targetID, argsHash string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	a, ok := s.m[id]
	if !ok {
		return ErrApprovalNotFound
	}
	if a.Status == "consumed" {
		return ErrApprovalConflict
	}
	if a.Status == "expired" || s.now().After(a.ExpiresAt) {
		a.Status = "expired"
		return ErrApprovalExpired
	}
	if a.Status != "confirmed" {
		return ErrApprovalForbidden
	}
	if actor.ActorID != a.ActorID || tool != a.Tool || targetID != a.TargetID || argsHash != a.ArgsHash {
		return ErrApprovalForbidden
	}
	a.Status = "consumed"
	a.ConsumedAt = s.now()
	return nil
}

func (s *ApprovalStore) Get(id string) (Approval, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	a, ok := s.m[id]
	if !ok {
		return Approval{}, false
	}
	return *a, true
}
