package httpapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/policy"
	"example.org/auguard/internal/tools"
)

const (
	MaxHeaderBytes  = 16 << 10
	RequestIDHeader = "X-Au-Guard-Request-Id"
)

type requestIDKey struct{}

type Ingestor interface {
	Ingest(context.Context, events.Event) (events.Decision, error)
}

type Readiness interface {
	Ready() bool
}

type Deps struct {
	Records   []authn.TokenRecord
	Artifacts *tools.ArtifactReader
	Hasher    *tools.HashArtifact
	Approvals *authn.ApprovalStore
	Reviews   *tools.ReviewLog
}

type Server struct {
	ingestor  Ingestor
	readiness Readiness
	deps      Deps
	auditMu   sync.Mutex
	audit     []AuditEntry
}

type AuditEntry struct {
	RequestID  string
	ActorID    string
	Role       string
	Tool       string
	Outcome    string
	ApprovalID string
}

func NewServer(ingestor Ingestor, readiness Readiness, deps Deps) *Server {
	return &Server{ingestor: ingestor, readiness: readiness, deps: deps}
}

func RequestIDFromContext(ctx context.Context) string {
	id, _ := ctx.Value(requestIDKey{}).(string)
	return id
}

func (s *Server) Handler() http.Handler {
	protected := authn.Middleware(s.deps.Records, http.HandlerFunc(s.protectedRoute))
	return withRequestID(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		switch {
		case path == "/healthz":
			if r.Method != http.MethodGet {
				methodNotAllowed(w, http.MethodGet)
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("ok"))
		case path == "/readyz":
			if r.Method != http.MethodGet {
				methodNotAllowed(w, http.MethodGet)
				return
			}
			if s.readiness == nil || s.readiness.Ready() {
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write([]byte("ready"))
				return
			}
			writeError(w, http.StatusServiceUnavailable, "not ready")
		case isProtectedPath(path):
			protected.ServeHTTP(w, r)
		default:
			writeError(w, http.StatusNotFound, "not found")
		}
	}))
}

func isProtectedPath(path string) bool {
	switch path {
	case "/v1/events", "/v1/tools/read_artifact", "/v1/tools/hash_artifact",
		"/v1/approvals", "/v1/tools/mark_reviewed":
		return true
	}
	return strings.HasPrefix(path, "/v1/approvals/") && strings.HasSuffix(path, "/confirm")
}

func (s *Server) protectedRoute(w http.ResponseWriter, r *http.Request) {
	p, ok := authn.FromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthenticated")
		return
	}
	path := r.URL.Path
	switch {
	case path == "/v1/events":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleEvents(w, r, p)
	case path == "/v1/tools/read_artifact":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleReadArtifact(w, r, p)
	case path == "/v1/tools/hash_artifact":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleHashArtifact(w, r, p)
	case path == "/v1/approvals":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleCreateApproval(w, r, p)
	case path == "/v1/tools/mark_reviewed":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleMarkReviewed(w, r, p)
	case strings.HasPrefix(path, "/v1/approvals/") && strings.HasSuffix(path, "/confirm"):
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleConfirmApproval(w, r, p)
	default:
		writeError(w, http.StatusNotFound, "not found")
	}
}

func (s *Server) readBody(r *http.Request) ([]byte, error) {
	if r.Body == nil {
		return nil, errEmptyBody
	}
	return io.ReadAll(io.LimitReader(r.Body, MaxBodyBytes+1))
}

func decodeJSON(raw []byte, dst any, max int64) error {
	if int64(len(raw)) > max {
		return errBodyTooLarge
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return fmt.Errorf("%w: %v", errBadJSON, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return errTrailing
	}
	return nil
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanIngest(p) {
		s.logAudit(r, p, "ingest", "deny", "")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.readiness != nil && !s.readiness.Ready() {
		writeError(w, http.StatusServiceUnavailable, "not ready")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	event, err := decodeEvent(body, MaxBodyBytes)
	if err != nil {
		switch {
		case errors.Is(err, errBodyTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, "body too large")
		case errors.Is(err, events.ErrInvalidEvent):
			writeError(w, http.StatusUnprocessableEntity, "invalid event")
		default:
			writeError(w, http.StatusBadRequest, "invalid request body")
		}
		return
	}
	decision, err := s.ingestor.Ingest(r.Context(), event)
	if err != nil {
		if errors.Is(err, events.ErrInvalidEvent) {
			writeError(w, http.StatusUnprocessableEntity, "invalid event")
			return
		}
		writeError(w, http.StatusInternalServerError, "processing failed")
		return
	}
	s.logAudit(r, p, "ingest", "allowed", "")
	writeJSON(w, http.StatusOK, decision)
}

type pathArgs struct {
	Path string `json:"path"`
}

func (s *Server) handleReadArtifact(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanInvoke(p, policy.ReadArtifact) {
		s.logAudit(r, p, "read_artifact", "deny", "")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Artifacts == nil {
		writeError(w, http.StatusServiceUnavailable, "artifacts unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args pathArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	data, err := s.deps.Artifacts.Read(r.Context(), args.Path)
	if err != nil {
		s.logAudit(r, p, "read_artifact", "deny", "")
		writeError(w, http.StatusUnprocessableEntity, "artifact rejected")
		return
	}
	s.logAudit(r, p, "read_artifact", "allowed", "")
	writeJSON(w, http.StatusOK, map[string]any{
		"path":    args.Path,
		"bytes":   len(data),
		"content": string(data),
	})
}

func (s *Server) handleHashArtifact(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanInvoke(p, policy.HashArtifact) {
		s.logAudit(r, p, "hash_artifact", "deny", "")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Hasher == nil {
		writeError(w, http.StatusServiceUnavailable, "hash unavailable")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args pathArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	res, err := s.deps.Hasher.Run(r.Context(), args.Path)
	if err != nil {
		s.logAudit(r, p, "hash_artifact", "deny", "")
		writeError(w, http.StatusUnprocessableEntity, "hash rejected")
		return
	}
	s.logAudit(r, p, "hash_artifact", "allowed", "")
	writeJSON(w, http.StatusOK, res)
}

type createApprovalArgs struct {
	Tool      string          `json:"tool"`
	Arguments json.RawMessage `json:"arguments"`
}

func (s *Server) handleCreateApproval(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args createApprovalArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	if args.Tool != string(policy.MarkReviewed) {
		writeError(w, http.StatusUnprocessableEntity, "unsupported tool")
		return
	}
	if !policy.CanRequestApproval(p, policy.MarkReviewed) {
		s.logAudit(r, p, "mark_reviewed", "deny", "")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	markArgs, err := tools.DecodeMarkReviewedArgs(args.Arguments)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid mark arguments")
		return
	}
	hash, err := tools.CanonicalMarkHash(markArgs)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "hash failed")
		return
	}
	if s.deps.Approvals == nil {
		writeError(w, http.StatusServiceUnavailable, "approvals unavailable")
		return
	}
	approval, err := s.deps.Approvals.Create(p.ActorID, args.Tool, markArgs.EventID, hash, 2*60*1e9)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "approval failed")
		return
	}
	s.logAudit(r, p, "mark_reviewed", "pending", approval.ID)
	writeJSON(w, http.StatusCreated, map[string]any{
		"id":         approval.ID,
		"actor_id":   approval.ActorID,
		"tool":       approval.Tool,
		"args_hash":  approval.ArgsHash,
		"expires_at": approval.ExpiresAt.UTC().Format("2006-01-02T15:04:05.999999999Z07:00"),
	})
}

func (s *Server) handleConfirmApproval(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanConfirm(p) {
		s.logAudit(r, p, "confirm", "deny", "")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	id := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/v1/approvals/"), "/confirm")
	if id == "" || strings.Contains(id, "/") {
		writeError(w, http.StatusNotFound, "not found")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	if len(body) == 0 {
		body = []byte("{}")
	}
	var empty struct{}
	if err := decodeJSON(body, &empty, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid body")
		return
	}
	if s.deps.Approvals == nil {
		writeError(w, http.StatusServiceUnavailable, "approvals unavailable")
		return
	}
	if err := s.deps.Approvals.Confirm(id, p); err != nil {
		s.logAudit(r, p, "confirm", "deny", id)
		writeError(w, approvalStatus(err), "approval rejected")
		return
	}
	s.logAudit(r, p, "confirm", "allowed", id)
	writeJSON(w, http.StatusOK, map[string]string{"id": id, "status": "confirmed"})
}

type markReviewedArgs struct {
	ApprovalID string          `json:"approval_id"`
	Arguments  json.RawMessage `json:"arguments"`
}

func (s *Server) handleMarkReviewed(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if p.Role != authn.Operator {
		s.logAudit(r, p, "mark_reviewed", "deny", "")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	body, err := s.readBody(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "cannot read body")
		return
	}
	var args markReviewedArgs
	if err := decodeJSON(body, &args, MaxBodyBytes); err != nil {
		writeError(w, http.StatusBadRequest, "invalid arguments")
		return
	}
	markArgs, err := tools.DecodeMarkReviewedArgs(args.Arguments)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid mark arguments")
		return
	}
	hash, err := tools.CanonicalMarkHash(markArgs)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "hash failed")
		return
	}
	if s.deps.Approvals == nil || s.deps.Reviews == nil {
		writeError(w, http.StatusServiceUnavailable, "approvals unavailable")
		return
	}
	err = s.deps.Approvals.Consume(args.ApprovalID, p, string(policy.MarkReviewed), markArgs.EventID, hash)
	if err != nil {
		s.logAudit(r, p, "mark_reviewed", "deny", args.ApprovalID)
		writeError(w, approvalStatus(err), "approval rejected")
		return
	}
	s.deps.Reviews.Add(tools.ReviewRecord{
		EventID:        markArgs.EventID,
		ActorID:        p.ActorID,
		ResolutionCode: markArgs.ResolutionCode,
		ApprovalID:     args.ApprovalID,
	})
	s.logAudit(r, p, "mark_reviewed", "allowed", args.ApprovalID)
	writeJSON(w, http.StatusOK, map[string]string{
		"event_id":        markArgs.EventID,
		"actor_id":        p.ActorID,
		"resolution_code": markArgs.ResolutionCode,
		"approval_id":     args.ApprovalID,
		"status":          "consumed",
	})
}

func approvalStatus(err error) int {
	switch {
	case errors.Is(err, authn.ErrApprovalNotFound):
		return http.StatusNotFound
	case errors.Is(err, authn.ErrApprovalExpired):
		return http.StatusGone
	case errors.Is(err, authn.ErrApprovalConflict):
		return http.StatusConflict
	case errors.Is(err, authn.ErrApprovalForbidden):
		return http.StatusForbidden
	default:
		return http.StatusInternalServerError
	}
}

func (s *Server) logAudit(r *http.Request, p authn.Principal, tool, outcome, approvalID string) {
	s.auditMu.Lock()
	defer s.auditMu.Unlock()
	s.audit = append(s.audit, AuditEntry{
		RequestID:  RequestIDFromContext(r.Context()),
		ActorID:    p.ActorID,
		Role:       string(p.Role),
		Tool:       tool,
		Outcome:    outcome,
		ApprovalID: approvalID,
	})
}

func (s *Server) AuditSnapshot() []AuditEntry {
	s.auditMu.Lock()
	defer s.auditMu.Unlock()
	return append([]AuditEntry(nil), s.audit...)
}

func withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newRequestID()
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func newRequestID() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return hex.EncodeToString(make([]byte, 16))
	}
	return hex.EncodeToString(raw)
}

func methodNotAllowed(w http.ResponseWriter, allowed string) {
	w.Header().Set("Allow", allowed)
	writeError(w, http.StatusMethodNotAllowed, "method not allowed")
}

func writeError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": msg})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
