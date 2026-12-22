package httpapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/observe"
	"example.org/auguard/internal/policy"
	"example.org/auguard/internal/store"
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
	Ping(context.Context) error
}

type Deps struct {
	Logger    *slog.Logger
	Records   []authn.TokenRecord
	Artifacts *tools.ArtifactReader
	Hasher    *tools.HashArtifact
	Store     *store.Store
}

type Server struct {
	ingestor  Ingestor
	readiness Readiness
	deps      Deps
	logger    *slog.Logger
}

type correlation struct {
	RequestID string
	RunID     string
	ActorID   string
	Role      string
}

type correlationKey struct{}

func correlationFrom(ctx context.Context) *correlation {
	c, _ := ctx.Value(correlationKey{}).(*correlation)
	return c
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(p []byte) (int, error) {
	if r.status == 0 {
		r.status = http.StatusOK
	}
	return r.ResponseWriter.Write(p)
}

func NewServer(ingestor Ingestor, readiness Readiness, deps Deps) *Server {
	logger := deps.Logger
	if logger == nil {
		logger = observe.NewLogger(io.Discard)
	}
	return &Server{ingestor: ingestor, readiness: readiness, deps: deps, logger: logger}
}

func RequestIDFromContext(ctx context.Context) string {
	id, _ := ctx.Value(requestIDKey{}).(string)
	return id
}

func (s *Server) Handler() http.Handler {
	protected := authn.Middleware(s.deps.Records, http.HandlerFunc(s.protectedRoute))
	return s.withRequestID(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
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
			s.handleReady(w, r)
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

func (s *Server) handleReady(w http.ResponseWriter, r *http.Request) {
	if s.readiness == nil {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 500*time.Millisecond)
	defer cancel()
	if err := s.readiness.Ping(ctx); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "not_ready"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
}

func (s *Server) protectedRoute(w http.ResponseWriter, r *http.Request) {
	p, ok := authn.FromContext(r.Context())
	if !ok {
		writeError(w, http.StatusUnauthorized, "unauthenticated")
		return
	}
	if corr := correlationFrom(r.Context()); corr != nil {
		corr.ActorID = p.ActorID
		corr.Role = string(p.Role)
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
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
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
	if !policy.CanIngest(p) {
		s.auditDenial(r, p, "ingest", "", "role_denied")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	runID := observe.NewID()
	if corr := correlationFrom(r.Context()); corr != nil {
		corr.RunID = runID
	}
	ctx := observe.WithRunID(r.Context(), runID)
	decision, err := s.ingestor.Ingest(ctx, event)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "processing failed")
		return
	}
	requestID := RequestIDFromContext(r.Context())
	if err := s.deps.Store.RecordEvent(ctx, requestID, p.ActorID, event, decision); err != nil {
		if errors.Is(err, store.ErrConflict) {
			writeError(w, http.StatusConflict, "event already exists")
			return
		}
		writeError(w, http.StatusInternalServerError, "storage failed")
		return
	}
	writeJSON(w, http.StatusOK, decision)
}

type pathArgs struct {
	Path string `json:"path"`
}

func (s *Server) handleReadArtifact(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanInvoke(p, policy.ReadArtifact) {
		s.auditDenial(r, p, "read_artifact", "", "role_denied")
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
		writeError(w, http.StatusUnprocessableEntity, "artifact rejected")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"path":    args.Path,
		"bytes":   len(data),
		"content": string(data),
	})
}

func (s *Server) handleHashArtifact(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanInvoke(p, policy.HashArtifact) {
		s.auditDenial(r, p, "hash_artifact", "", "role_denied")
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
		writeError(w, http.StatusUnprocessableEntity, "hash rejected")
		return
	}
	writeJSON(w, http.StatusOK, res)
}

type createApprovalArgs struct {
	Tool      string          `json:"tool"`
	Arguments json.RawMessage `json:"arguments"`
}

func (s *Server) handleCreateApproval(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
		return
	}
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
		s.auditDenial(r, p, "mark_reviewed", "", "role_denied")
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
	approval, err := s.deps.Store.CreateApproval(r.Context(), p.ActorID, args.Tool, markArgs.EventID, hash, 2*time.Minute)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "approval failed")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"id":         approval.ID,
		"actor_id":   approval.ActorID,
		"tool":       approval.Tool,
		"args_hash":  approval.ArgsHash,
		"expires_at": approval.ExpiresAt.UTC().Format(time.RFC3339Nano),
	})
}

func (s *Server) handleConfirmApproval(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if !policy.CanConfirm(p) {
		s.auditDenial(r, p, "confirm", "", "role_denied")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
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
	if err := s.deps.Store.ConfirmApproval(r.Context(), id, p); err != nil {
		s.auditDenial(r, p, "confirm", id, "approval_rejected")
		writeError(w, storeStatus(err), "approval rejected")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"id": id, "status": "confirmed"})
}

type markReviewedArgs struct {
	ApprovalID string          `json:"approval_id"`
	Arguments  json.RawMessage `json:"arguments"`
}

func (s *Server) handleMarkReviewed(w http.ResponseWriter, r *http.Request, p authn.Principal) {
	if p.Role != authn.Operator {
		s.auditDenial(r, p, "mark_reviewed", "", "role_denied")
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}
	if s.deps.Store == nil {
		writeError(w, http.StatusServiceUnavailable, "store unavailable")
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
	key := r.Header.Get("Idempotency-Key")
	if key == "" {
		key = newID()
	}
	req := store.ActionRequest{
		ActorID:    p.ActorID,
		Key:        key,
		Tool:       string(policy.MarkReviewed),
		ArgsHash:   hash,
		ApprovalID: args.ApprovalID,
	}
	if args.ApprovalID != "" {
		a, err := s.deps.Store.GetApproval(r.Context(), args.ApprovalID)
		if err != nil {
			s.auditDenial(r, p, "mark_reviewed", args.ApprovalID, "approval_rejected")
			writeError(w, storeStatus(err), "approval rejected")
			return
		}
		if a.ActorID != p.ActorID || a.Tool != string(policy.MarkReviewed) || a.TargetID != markArgs.EventID || a.ArgsHash != hash {
			s.auditDenial(r, p, "mark_reviewed", args.ApprovalID, "binding_denied")
			writeError(w, http.StatusForbidden, "approval rejected")
			return
		}
	}
	if saved, replayed, err := s.deps.Store.IdempotencyLookup(r.Context(), p.ActorID, key, string(policy.MarkReviewed), hash); err != nil {
		writeError(w, storeStatus(err), "approval rejected")
		return
	} else if replayed {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Idempotency-Replayed", "true")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(saved)
		return
	}
	exists, err := s.deps.Store.EventExists(r.Context(), markArgs.EventID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "storage failed")
		return
	}
	if !exists {
		writeError(w, http.StatusUnprocessableEntity, "event not found")
		return
	}
	result, err := s.deps.Store.ExecuteAction(r.Context(), req, func(ctx context.Context, tx *sql.Tx) ([]byte, error) {
		_, err := tx.ExecContext(ctx,
			`INSERT INTO review_actions(approval_id,event_id,actor_id,resolution_code,created_at)
			 VALUES(?,?,?,?,?)`,
			args.ApprovalID, markArgs.EventID, p.ActorID, markArgs.ResolutionCode,
			time.Now().UTC().Format(time.RFC3339Nano),
		)
		if err != nil {
			return nil, err
		}
		return json.Marshal(map[string]string{
			"event_id":        markArgs.EventID,
			"actor_id":        p.ActorID,
			"resolution_code": markArgs.ResolutionCode,
			"approval_id":     args.ApprovalID,
			"status":          "consumed",
		})
	})
	if err != nil {
		s.auditDenial(r, p, "mark_reviewed", args.ApprovalID, "approval_rejected")
		writeError(w, storeStatus(err), "approval rejected")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if result.Replayed {
		w.Header().Set("Idempotency-Replayed", "true")
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(result.JSON)
}

func storeStatus(err error) int {
	switch {
	case errors.Is(err, store.ErrNotFound):
		return http.StatusNotFound
	case errors.Is(err, store.ErrExpired):
		return http.StatusGone
	case errors.Is(err, store.ErrConflict), errors.Is(err, store.ErrIdempotencyConflict):
		return http.StatusConflict
	case errors.Is(err, store.ErrForbidden):
		return http.StatusForbidden
	default:
		return http.StatusInternalServerError
	}
}

// auditDenial фиксирует отказ отдельной транзакцией. Ошибка журнала не меняет
// ответ клиенту, но и не скрывается: она попадает в stderr как категория.
func (s *Server) auditDenial(r *http.Request, p authn.Principal, action, target, reason string) {
	if s.deps.Store == nil {
		return
	}
	_ = s.deps.Store.RecordDenial(r.Context(), RequestIDFromContext(r.Context()),
		p.ActorID, action, target, reason)
}

func (s *Server) withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newID()
		corr := &correlation{RequestID: id}
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		ctx = context.WithValue(ctx, correlationKey{}, corr)
		rec := &statusRecorder{ResponseWriter: w}
		start := time.Now()
		next.ServeHTTP(rec, r.WithContext(ctx))
		if rec.status == 0 {
			rec.status = http.StatusOK
		}
		s.logRequest(r, corr, rec.status, time.Since(start))
	})
}

func outcomeFor(status int) (string, string) {
	switch {
	case status >= 200 && status < 300:
		return "allowed", ""
	case status == http.StatusUnauthorized, status == http.StatusForbidden:
		return "denied", observe.CategoryDenied
	case status == http.StatusBadRequest:
		return "rejected", observe.CategoryBadJSON
	case status == http.StatusUnprocessableEntity:
		return "rejected", observe.CategoryInvalidEvent
	case status == http.StatusRequestEntityTooLarge:
		return "rejected", observe.CategoryTooLarge
	case status == http.StatusNotFound:
		return "rejected", observe.CategoryNotFound
	case status == http.StatusMethodNotAllowed:
		return "rejected", observe.CategoryMethod
	case status == http.StatusConflict:
		return "rejected", observe.CategoryConflict
	case status == http.StatusGone:
		return "rejected", observe.CategoryExpired
	case status == http.StatusServiceUnavailable:
		return "unavailable", observe.CategoryDBUnavailable
	default:
		return "error", observe.CategoryInternal
	}
}

// logRequest пишет только безопасные поля корреляции.
func (s *Server) logRequest(r *http.Request, corr *correlation, status int, d time.Duration) {
	outcome, category := outcomeFor(status)
	attrs := []any{
		"request_id", corr.RequestID,
		"route", r.URL.Path,
		"method", r.Method,
		"status", status,
		"outcome", outcome,
		"duration_ms", d.Milliseconds(),
	}
	if corr.RunID != "" {
		attrs = append(attrs, "run_id", corr.RunID)
	}
	if corr.ActorID != "" {
		attrs = append(attrs, "actor_id", corr.ActorID, "role", corr.Role)
	}
	if category != "" {
		attrs = append(attrs, "error_category", category)
	}
	s.logger.Info("http_request", attrs...)
}

func newID() string {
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
