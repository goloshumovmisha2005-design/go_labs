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
