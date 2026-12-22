package tools

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"

	"example.org/auguard/internal/events"
)

var ErrInvalidMarkArgs = errors.New("invalid mark_reviewed arguments")

type MarkReviewedArgs struct {
	EventID        string `json:"event_id"`
	ResolutionCode string `json:"resolution_code"`
}

func DecodeMarkReviewedArgs(raw []byte) (MarkReviewedArgs, error) {
	if len(raw) > 64*1024 {
		return MarkReviewedArgs{}, ErrInvalidMarkArgs
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var args MarkReviewedArgs
	if err := dec.Decode(&args); err != nil {
		return MarkReviewedArgs{}, fmt.Errorf("%w: %v", ErrInvalidMarkArgs, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return MarkReviewedArgs{}, ErrInvalidMarkArgs
	}
	if err := args.Validate(); err != nil {
		return MarkReviewedArgs{}, err
	}
	return args, nil
}

func (a MarkReviewedArgs) Validate() error {
	probe := events.Event{ID: a.EventID, Kind: "auth", Severity: 0}
	if err := probe.Validate(); err != nil {
		return ErrInvalidMarkArgs
	}
	switch a.ResolutionCode {
	case "investigated", "false_positive", "follow_up":
		return nil
	default:
		return ErrInvalidMarkArgs
	}
}

func CanonicalMarkHash(a MarkReviewedArgs) (string, error) {
	raw, err := json.Marshal(a)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(append([]byte("au_guard/mark_reviewed/v1\n"), raw...))
	return hex.EncodeToString(sum[:]), nil
}

type ReviewRecord struct {
	EventID        string
	ActorID        string
	ResolutionCode string
	ApprovalID     string
}

type ReviewLog struct {
	mu      sync.Mutex
	records []ReviewRecord
}

func (l *ReviewLog) Add(rec ReviewRecord) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.records = append(l.records, rec)
}

func (l *ReviewLog) Snapshot() []ReviewRecord {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]ReviewRecord(nil), l.records...)
}
