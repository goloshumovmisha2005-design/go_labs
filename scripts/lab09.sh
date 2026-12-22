#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
[ -f internal/httpapi/server.go ] || { echo "Сначала ЛР8"; exit 1; }
mkdir -p internal/authn internal/policy evidence/lab09 var/artifacts

cp -a testdata/artifacts/. var/artifacts/ 2>/dev/null || true

cat > internal/authn/authn.go <<'EOF'
package authn

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

type Role string

const (
	Reader        Role = "reader"
	Operator      Role = "operator"
	Administrator Role = "administrator"
)

type Principal struct {
	ActorID string
	Role    Role
}

type TokenRecord struct {
	ActorID string
	Role    Role
	SHA256  [32]byte
}

type ctxKey struct{}

func FromContext(ctx context.Context) (Principal, bool) {
	p, ok := ctx.Value(ctxKey{}).(Principal)
	return p, ok
}

func Middleware(records []TokenRecord, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p, ok := Authenticate(r, records)
		if !ok {
			writeUnauthenticated(w)
			return
		}
		ctx := context.WithValue(r.Context(), ctxKey{}, p)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func Authenticate(r *http.Request, records []TokenRecord) (Principal, bool) {
	values := r.Header.Values("Authorization")
	if len(values) != 1 {
		return Principal{}, false
	}
	const prefix = "Bearer "
	if !strings.HasPrefix(values[0], prefix) {
		return Principal{}, false
	}
	token := strings.TrimSpace(strings.TrimPrefix(values[0], prefix))
	if token == "" {
		return Principal{}, false
	}
	sum := sha256.Sum256([]byte(token))
	for _, rec := range records {
		if subtle.ConstantTimeCompare(sum[:], rec.SHA256[:]) == 1 {
			return Principal{ActorID: rec.ActorID, Role: rec.Role}, true
		}
	}
	return Principal{}, false
}

func writeUnauthenticated(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusUnauthorized)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": "unauthenticated"})
}

func validRole(role string) (Role, bool) {
	switch Role(role) {
	case Reader, Operator, Administrator:
		return Role(role), true
	default:
		return "", false
	}
}

func withinDir(path, root string) bool {
	rel, err := filepath.Rel(root, path)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

type tokenConfig struct {
	Tokens []struct {
		ActorID   string `json:"actor_id"`
		Role      string `json:"role"`
		TokenFile string `json:"token_file"`
	} `json:"tokens"`
}

func LoadTokens(configPath, checkoutRoot string) ([]TokenRecord, error) {
	absConfig, err := filepath.Abs(configPath)
	if err != nil {
		return nil, fmt.Errorf("tokens path: %w", err)
	}
	absRoot, err := filepath.Abs(checkoutRoot)
	if err != nil {
		return nil, fmt.Errorf("checkout path: %w", err)
	}
	if withinDir(absConfig, absRoot) {
		return nil, errors.New("tokens config must be outside git checkout")
	}
	info, err := os.Stat(absConfig)
	if err != nil {
		return nil, fmt.Errorf("tokens config: %w", err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		return nil, errors.New("tokens config must be 0600")
	}
	raw, err := os.ReadFile(absConfig)
	if err != nil {
		return nil, fmt.Errorf("read tokens config: %w", err)
	}
	if len(raw) > 1<<20 {
		return nil, errors.New("tokens config too large")
	}
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	var cfg tokenConfig
	if err := dec.Decode(&cfg); err != nil {
		return nil, fmt.Errorf("tokens config json: %w", err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return nil, errors.New("tokens config must contain one JSON object")
	}
	seen := make(map[string]bool)
	var records []TokenRecord
	for _, entry := range cfg.Tokens {
		if entry.ActorID == "" || seen[entry.ActorID] {
			return nil, errors.New("duplicate or empty actor_id")
		}
		seen[entry.ActorID] = true
		role, ok := validRole(entry.Role)
		if !ok {
			return nil, fmt.Errorf("unknown role for actor %s", entry.ActorID)
		}
		if !filepath.IsAbs(entry.TokenFile) {
			return nil, errors.New("token_file must be absolute")
		}
		if withinDir(entry.TokenFile, absRoot) {
			return nil, errors.New("token_file must be outside git checkout")
		}
		ti, err := os.Stat(entry.TokenFile)
		if err != nil {
			return nil, fmt.Errorf("token file: %w", err)
		}
		if ti.Mode().Perm()&0o077 != 0 {
			return nil, errors.New("token file must be 0600")
		}
		tokenRaw, err := os.ReadFile(entry.TokenFile)
		if err != nil {
			return nil, fmt.Errorf("read token file: %w", err)
		}
		token := strings.TrimRight(string(tokenRaw), "\n")
		if token == "" {
			return nil, errors.New("empty token")
		}
		sum := sha256.Sum256([]byte(token))
		records = append(records, TokenRecord{ActorID: entry.ActorID, Role: role, SHA256: sum})
	}
	if len(records) == 0 {
		return nil, errors.New("no tokens configured")
	}
	return records, nil
}
EOF

cat > internal/authn/token_init.go <<'EOF'
package authn

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

type InitResult struct {
	TokensJSON string
	Files      map[string]string
}

func newTokenFile(path string) error {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return err
	}
	token := base64.RawURLEncoding.EncodeToString(raw) + "\n"
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := io.WriteString(f, token); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return err
	}
	return f.Close()
}

func InitTokens(dir string) (InitResult, error) {
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return InitResult{}, err
	}
	if err := os.MkdirAll(absDir, 0o700); err != nil {
		return InitResult{}, err
	}
	if err := os.Chmod(absDir, 0o700); err != nil {
		return InitResult{}, err
	}
	actors := []struct {
		actor string
		role  Role
		file  string
	}{
		{"student-reader", Reader, "reader.token"},
		{"student-operator", Operator, "operator.token"},
		{"course-admin", Administrator, "admin.token"},
	}
	tokensJSON := filepath.Join(absDir, "tokens.json")
	if _, err := os.Stat(tokensJSON); err == nil {
		return InitResult{}, errors.New("tokens.json already exists")
	}
	files := make(map[string]string)
	for _, a := range actors {
		p := filepath.Join(absDir, a.file)
		if _, err := os.Stat(p); err == nil {
			return InitResult{}, fmt.Errorf("token file already exists: %s", p)
		}
		files[a.actor] = p
	}
	for _, a := range actors {
		if err := newTokenFile(files[a.actor]); err != nil {
			return InitResult{}, err
		}
	}
	cfg := tokenConfig{}
	for _, a := range actors {
		cfg.Tokens = append(cfg.Tokens, struct {
			ActorID   string `json:"actor_id"`
			Role      string `json:"role"`
			TokenFile string `json:"token_file"`
		}{ActorID: a.actor, Role: string(a.role), TokenFile: files[a.actor]})
	}
	raw, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return InitResult{}, err
	}
	raw = append(raw, '\n')
	f, err := os.OpenFile(tokensJSON, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return InitResult{}, err
	}
	if _, err := f.Write(raw); err != nil {
		_ = f.Close()
		return InitResult{}, err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return InitResult{}, err
	}
	if err := f.Close(); err != nil {
		return InitResult{}, err
	}
	return InitResult{TokensJSON: tokensJSON, Files: files}, nil
}
EOF

cat > internal/authn/approval.go <<'EOF'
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
EOF

cat > internal/policy/policy.go <<'EOF'
package policy

import "example.org/auguard/internal/authn"

type Tool string

const (
	ReadArtifact Tool = "read_artifact"
	HashArtifact Tool = "hash_artifact"
	MarkReviewed Tool = "mark_reviewed"
)

func CanIngest(p authn.Principal) bool {
	return p.Role == authn.Operator || p.Role == authn.Administrator
}

func CanInvoke(p authn.Principal, tool Tool) bool {
	switch tool {
	case ReadArtifact:
		return p.Role == authn.Reader || p.Role == authn.Operator || p.Role == authn.Administrator
	case HashArtifact:
		return p.Role == authn.Operator || p.Role == authn.Administrator
	case MarkReviewed:
		return false
	default:
		return false
	}
}

func CanRequestApproval(p authn.Principal, tool Tool) bool {
	return p.Role == authn.Operator && tool == MarkReviewed
}

func CanConfirm(p authn.Principal) bool {
	return p.Role == authn.Administrator
}
EOF

cat > internal/tools/mark_reviewed.go <<'EOF'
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
EOF

cat > internal/httpapi/server.go <<'EOF'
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
EOF

cat > internal/cli/run.go <<'EOF'
package cli

import (
	"strings"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/pipeline"
	"example.org/auguard/internal/tools"
)

func Run(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 {
		usage(errOut)
		return 2
	}
	switch args[0] {
	case "ingest":
		return runIngest(ctx, args[1:], in, out, errOut)
	case "serve":
		return runServe(ctx, args[1:], errOut)
	case "token":
		return runToken(args[1:], out, errOut)
	default:
		usage(errOut)
		return 2
	}
}

func usage(errOut io.Writer) {
	fmt.Fprintln(errOut, "usage: au-guard ingest [--input -|FILE] [--workers N] [--queue N] [--max-events N] [--timeout D] [--hash-timeout D]")
	fmt.Fprintln(errOut, "usage: au-guard serve [--addr 127.0.0.1:PORT] --tokens-file PATH [--artifact-root DIR]")
	fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
}

func runIngest(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	cfg := config.Default()
	input := "-"
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch arg {
		case "--input", "--workers", "--queue", "--max-events", "--timeout", "--hash-timeout":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", arg)
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", arg)
			return 2
		}
		i++
		val := args[i]
		switch arg {
		case "--input":
			input = val
		case "--workers":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid workers")
				return 2
			}
			cfg.Workers = n
		case "--queue":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid queue")
				return 2
			}
			cfg.Queue = n
		case "--max-events":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid max-events")
				return 2
			}
			cfg.MaxEvents = n
		case "--timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid timeout")
				return 2
			}
			cfg.Timeout = d
		case "--hash-timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid hash timeout")
				return 2
			}
			cfg.HashTimeout = d
		}
	}
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Timeout)
	defer cancel()

	var source io.Reader = in
	if input != "-" {
		f, err := os.Open(input)
		if err != nil {
			fmt.Fprintln(errOut, "cannot open input")
			return 4
		}
		defer f.Close()
		source = f
	}

	src := pipeline.NewJSONLSource(source, cfg.MaxLineBytes, cfg.MaxEvents)
	enc := json.NewEncoder(out)
	stats, err := pipeline.Process(runCtx, src, pipeline.RuleHandler{},
		cfg.Workers, cfg.Queue,
		func(d events.Decision) error { return enc.Encode(d) })
	fmt.Fprintf(errOut, "read=%d succeeded=%d rejected=%d failed=%d\n",
		stats.Read, stats.Succeeded, stats.Rejected, stats.Failed)
	if err != nil {
		return classify(runCtx, err, errOut, "process")
	}
	return 0
}

type ruleIngestor struct{}

func (ruleIngestor) Ingest(ctx context.Context, e events.Event) (events.Decision, error) {
	return pipeline.RuleHandler{}.Handle(ctx, e)
}

type readyTrue struct{}

func (readyTrue) Ready() bool { return true }

func runServe(ctx context.Context, args []string, errOut io.Writer) int {
	addr := "127.0.0.1:8080"
	tokensFile := ""
	artifactRoot := "var/artifacts"
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--addr", "--tokens-file", "--artifact-root":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", args[i])
			return 2
		}
		i++
		switch args[i-1] {
		case "--addr":
			addr = args[i]
		case "--tokens-file":
			tokensFile = args[i]
		case "--artifact-root":
			artifactRoot = args[i]
		}
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" {
		fmt.Fprintln(errOut, "serve addr must be 127.0.0.1:PORT")
		return 2
	}
	if tokensFile == "" {
		fmt.Fprintln(errOut, "serve requires --tokens-file")
		return 2
	}
	cfg := config.Default()
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	wd, err := os.Getwd()
	if err != nil {
		fmt.Fprintln(errOut, "cannot determine checkout root")
		return 4
	}
	records, err := authn.LoadTokens(tokensFile, wd)
	if err != nil {
		fmt.Fprintln(errOut, "tokens configuration rejected")
		return 4
	}
	artifacts, err := tools.NewArtifactReader(artifactRoot, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(errOut, "artifact root unavailable")
		return 4
	}
	defer artifacts.Close()
	hasher, err := tools.NewHashArtifact(artifacts, cfg.HashTimeout)
	if err != nil {
		fmt.Fprintln(errOut, "hash configuration invalid")
		return 2
	}
	server := httpapi.NewServer(ruleIngestor{}, readyTrue{}, httpapi.Deps{
		Records:   records,
		Artifacts: artifacts,
		Hasher:    hasher,
		Approvals: authn.NewApprovalStore(),
		Reviews:   &tools.ReviewLog{},
	})
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           server.Handler(),
		ReadTimeout:       2 * time.Second,
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      5 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    httpapi.MaxHeaderBytes,
		BaseContext: func(_ net.Listener) context.Context {
			return ctx
		},
	}
	errCh := make(chan error, 1)
	go func() { errCh <- httpServer.ListenAndServe() }()
	select {
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return 0
		}
		fmt.Fprintln(errOut, "serve failed")
		return 4
	case <-ctx.Done():
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := httpServer.Shutdown(shutdownCtx); err != nil {
		fmt.Fprintln(errOut, "shutdown failed")
		return 4
	}
	return 0
}

func runToken(args []string, out, errOut io.Writer) int {
	if len(args) == 0 || args[0] != "init" {
		fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
		return 2
	}
	outDir := ""
	for i := 1; i < len(args); i++ {
		if args[i] != "--out-dir" {
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintln(errOut, "missing value for --out-dir")
			return 2
		}
		i++
		outDir = args[i]
	}
	if outDir == "" {
		fmt.Fprintln(errOut, "missing --out-dir")
		return 2
	}
	res, err := authn.InitTokens(outDir)
	if err != nil {
		fmt.Fprintln(errOut, "token init failed")
		return 4
	}
	fmt.Fprintf(out, "tokens_json=%s\n", res.TokensJSON)
	for actor, path := range res.Files {
		fmt.Fprintf(out, "actor=%s token_file=%s\n", actor, path)
	}
	return 0
}

func classify(ctx context.Context, err error, errOut io.Writer, stage string) int {
	if errors.Is(err, context.DeadlineExceeded) {
		fmt.Fprintln(errOut, "deadline exceeded")
		return 5
	}
	if errors.Is(err, context.Canceled) {
		fmt.Fprintln(errOut, "canceled")
		return 130
	}
	if ctxErr := ctx.Err(); ctxErr != nil {
		if errors.Is(ctxErr, context.DeadlineExceeded) {
			fmt.Fprintln(errOut, "deadline exceeded")
			return 5
		}
		fmt.Fprintln(errOut, "canceled")
		return 130
	}
	if errors.Is(err, pipeline.ErrInvalidPoolConfig) {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	if errors.Is(err, events.ErrInvalidEvent) ||
		errors.Is(err, pipeline.ErrRejected) ||
		errors.Is(err, pipeline.ErrTrailingJSON) ||
		errors.Is(err, pipeline.ErrLineTooLong) ||
		errors.Is(err, pipeline.ErrEmptyLine) ||
		errors.Is(err, pipeline.ErrMaxEvents) {
		fmt.Fprintf(errOut, "%s: invalid data\n", stage)
		return 3
	}
	var syntaxErr *json.SyntaxError
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &syntaxErr) || errors.As(err, &typeErr)  ||
		strings.Contains(err.Error(), "json: unknown field"){
		fmt.Fprintf(errOut, "%s: invalid json\n", stage)
		return 3
	}
	fmt.Fprintf(errOut, "%s: infrastructure error\n", stage)
	return 4
}
EOF

cat > internal/policy/policy_test.go <<'EOF'
package policy_test

import (
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/policy"
)

func TestCanInvokeMatrix(t *testing.T) {
	cases := []struct {
		name  string
		role  authn.Role
		tool  policy.Tool
		allow bool
	}{
		{"reader_read", authn.Reader, policy.ReadArtifact, true},
		{"reader_hash", authn.Reader, policy.HashArtifact, false},
		{"reader_mark", authn.Reader, policy.MarkReviewed, false},
		{"operator_read", authn.Operator, policy.ReadArtifact, true},
		{"operator_hash", authn.Operator, policy.HashArtifact, true},
		{"operator_mark_direct", authn.Operator, policy.MarkReviewed, false},
		{"admin_read", authn.Administrator, policy.ReadArtifact, true},
		{"admin_hash", authn.Administrator, policy.HashArtifact, true},
		{"admin_mark_direct", authn.Administrator, policy.MarkReviewed, false},
		{"unknown_role", authn.Role("owner"), policy.ReadArtifact, false},
		{"unknown_tool", authn.Operator, policy.Tool("shell"), false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			p := authn.Principal{ActorID: "a", Role: tc.role}
			if got := policy.CanInvoke(p, tc.tool); got != tc.allow {
				t.Fatalf("CanInvoke(%s,%s)=%v want %v", tc.role, tc.tool, got, tc.allow)
			}
		})
	}
}

func TestApprovalAndConfirmRoles(t *testing.T) {
	operator := authn.Principal{ActorID: "op", Role: authn.Operator}
	admin := authn.Principal{ActorID: "admin", Role: authn.Administrator}
	reader := authn.Principal{ActorID: "reader", Role: authn.Reader}
	if !policy.CanRequestApproval(operator, policy.MarkReviewed) {
		t.Fatal("operator must request mark approval")
	}
	if policy.CanRequestApproval(admin, policy.MarkReviewed) {
		t.Fatal("admin must not request mark approval")
	}
	if policy.CanRequestApproval(reader, policy.MarkReviewed) {
		t.Fatal("reader must not request mark approval")
	}
	if !policy.CanConfirm(admin) {
		t.Fatal("admin must confirm")
	}
	if policy.CanConfirm(operator) || policy.CanConfirm(reader) {
		t.Fatal("only admin confirms")
	}
}

func TestCanIngest(t *testing.T) {
	if policy.CanIngest(authn.Principal{Role: authn.Reader}) {
		t.Fatal("reader cannot ingest")
	}
	if !policy.CanIngest(authn.Principal{Role: authn.Operator}) {
		t.Fatal("operator can ingest")
	}
	if !policy.CanIngest(authn.Principal{Role: authn.Administrator}) {
		t.Fatal("admin can ingest")
	}
}
EOF

cat > internal/authn/authn_test.go <<'EOF'
package authn_test

import (
	"crypto/sha256"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"example.org/auguard/internal/authn"
)

func record(actor string, role authn.Role, token string) authn.TokenRecord {
	return authn.TokenRecord{ActorID: actor, Role: role, SHA256: sha256.Sum256([]byte(token))}
}

func TestMiddlewareAuthentication(t *testing.T) {
	records := []authn.TokenRecord{record("op", authn.Operator, "good-token")}
	handler := authn.Middleware(records, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p, ok := authn.FromContext(r.Context())
		if !ok {
			t.Error("principal missing")
			w.WriteHeader(500)
			return
		}
		if p.ActorID != "op" || p.Role != authn.Operator {
			t.Errorf("principal=%+v", p)
		}
		w.WriteHeader(200)
	}))

	cases := []struct {
		name   string
		header []string
		want   int
	}{
		{"no_auth", nil, 401},
		{"bad_token", []string{"Bearer bad"}, 401},
		{"good", []string{"Bearer good-token"}, 200},
		{"duplicate", []string{"Bearer good-token", "Bearer good-token"}, 401},
		{"wrong_scheme", []string{"Basic good-token"}, 401},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest("GET", "/", nil)
			for _, h := range tc.header {
				req.Header.Add("Authorization", h)
			}
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			if rec.Code != tc.want {
				t.Fatalf("code=%d want %d", rec.Code, tc.want)
			}
		})
	}
}

func TestInitTokensAndLoad(t *testing.T) {
	dir := t.TempDir()
	res, err := authn.InitTokens(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := authn.InitTokens(dir); err == nil {
		t.Fatal("repeat init must fail")
	}
	records, err := authn.LoadTokens(res.TokensJSON, filepath.Join(dir, "checkout"))
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	if len(records) != 3 {
		t.Fatalf("records=%d", len(records))
	}
	info, err := os.Stat(res.TokensJSON)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		t.Fatalf("tokens.json mode=%o", info.Mode().Perm())
	}
}

func TestLoadTokensRejectsInsideCheckout(t *testing.T) {
	dir := t.TempDir()
	res, err := authn.InitTokens(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := authn.LoadTokens(res.TokensJSON, dir); err == nil {
		t.Fatal("tokens inside checkout must be rejected")
	}
}
EOF

cat > internal/authn/approval_test.go <<'EOF'
package authn

import (
	"errors"
	"testing"
	"time"
)

func TestApprovalBindingAndOneUse(t *testing.T) {
	s := NewApprovalStore()
	now := time.Unix(1000, 0)
	s.now = func() time.Time { return now }

	a, err := s.Create("op-1", "mark_reviewed", "evt-11", "hash-A", 2*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	admin := Principal{ActorID: "admin-2", Role: Administrator}
	if err := s.Confirm(a.ID, Principal{ActorID: "op-1", Role: Administrator}); !errors.Is(err, ErrApprovalForbidden) {
		t.Fatalf("same actor confirm: %v", err)
	}
	if err := s.Confirm(a.ID, admin); err != nil {
		t.Fatalf("confirm: %v", err)
	}
	if err := s.Confirm(a.ID, admin); !errors.Is(err, ErrApprovalConflict) {
		t.Fatalf("repeat confirm: %v", err)
	}

	operator := Principal{ActorID: "op-1", Role: Operator}
	cases := []struct {
		name             string
		actor            Principal
		tool, target, hash string
		want             error
	}{
		{"wrong_actor", Principal{ActorID: "op-2", Role: Operator}, "mark_reviewed", "evt-11", "hash-A", ErrApprovalForbidden},
		{"wrong_tool", operator, "hash_artifact", "evt-11", "hash-A", ErrApprovalForbidden},
		{"wrong_target", operator, "mark_reviewed", "evt-12", "hash-A", ErrApprovalForbidden},
		{"wrong_hash", operator, "mark_reviewed", "evt-11", "hash-B", ErrApprovalForbidden},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := s.Consume(a.ID, tc.actor, tc.tool, tc.target, tc.hash)
			if !errors.Is(err, tc.want) {
				t.Fatalf("err=%v want %v", err, tc.want)
			}
			got, _ := s.Get(a.ID)
			if got.Status == "consumed" {
				t.Fatal("approval must not be consumed on denied binding")
			}
		})
	}

	if err := s.Consume(a.ID, operator, "mark_reviewed", "evt-11", "hash-A"); err != nil {
		t.Fatalf("consume: %v", err)
	}
	if err := s.Consume(a.ID, operator, "mark_reviewed", "evt-11", "hash-A"); !errors.Is(err, ErrApprovalConflict) {
		t.Fatalf("repeat consume: %v", err)
	}
}

func TestApprovalExpiry(t *testing.T) {
	s := NewApprovalStore()
	now := time.Unix(1000, 0)
	s.now = func() time.Time { return now }
	a, err := s.Create("op-1", "mark_reviewed", "evt-11", "hash-A", time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	now = now.Add(2 * time.Minute)
	admin := Principal{ActorID: "admin-2", Role: Administrator}
	if err := s.Confirm(a.ID, admin); !errors.Is(err, ErrApprovalExpired) {
		t.Fatalf("expired confirm: %v", err)
	}
	got, _ := s.Get(a.ID)
	if got.Status != "expired" {
		t.Fatalf("status=%s", got.Status)
	}
}
EOF

cat > internal/tools/mark_reviewed_test.go <<'EOF'
package tools_test

import (
	"testing"

	"example.org/auguard/internal/tools"
)

func TestDecodeMarkReviewedArgsStrict(t *testing.T) {
	good := `{"event_id":"evt-007","resolution_code":"investigated"}`
	if _, err := tools.DecodeMarkReviewedArgs([]byte(good)); err != nil {
		t.Fatalf("good: %v", err)
	}
	bad := []string{
		`{}`,
		`{"event_id":"evt-007","resolution_code":"unknown"}`,
		`{"event_id":"evt-007","resolution_code":"investigated","role":"administrator"}`,
		`{"event_id":"evt-007","resolution_code":"investigated"}{"event_id":"x","resolution_code":"investigated"}`,
		`{"event_id":"../x","resolution_code":"investigated"}`,
	}
	for _, raw := range bad {
		if _, err := tools.DecodeMarkReviewedArgs([]byte(raw)); err == nil {
			t.Fatalf("must reject %s", raw)
		}
	}
}

func TestCanonicalHashIgnoresInputKeyOrder(t *testing.T) {
	a := tools.MarkReviewedArgs{EventID: "evt-007", ResolutionCode: "investigated"}
	b := tools.MarkReviewedArgs{EventID: "evt-007", ResolutionCode: "investigated"}
	ha, err := tools.CanonicalMarkHash(a)
	if err != nil {
		t.Fatal(err)
	}
	hb, err := tools.CanonicalMarkHash(b)
	if err != nil {
		t.Fatal(err)
	}
	if ha != hb || len(ha) != 64 {
		t.Fatalf("hash mismatch %s %s", ha, hb)
	}
}
EOF

cat > internal/httpapi/server_test.go <<'EOF'
package httpapi_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/tools"
)

type fakeIngestor struct {
	calls int
	err   error
}

func (f *fakeIngestor) Ingest(_ context.Context, e events.Event) (events.Decision, error) {
	f.calls++
	if f.err != nil {
		return events.Decision{}, f.err
	}
	return events.Decision{EventID: e.ID, Action: "observe", Reason: "test_rule"}, nil
}

type fakeReadiness struct{ ready bool }

func (f fakeReadiness) Ready() bool { return f.ready }

func testRecord(actor string, role authn.Role, token string) authn.TokenRecord {
	return authn.TokenRecord{ActorID: actor, Role: role, SHA256: sha256.Sum256([]byte(token))}
}

func testRecords() []authn.TokenRecord {
	return []authn.TokenRecord{
		testRecord("reader-1", authn.Reader, "reader-token"),
		testRecord("operator-1", authn.Operator, "operator-token"),
		testRecord("admin-1", authn.Administrator, "admin-token"),
	}
}

func doReq(t *testing.T, h http.Handler, method, path, token string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, bytes.NewReader(body))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func newTestServer(t *testing.T, ing *fakeIngestor, deps httpapi.Deps) http.Handler {
	t.Helper()
	if deps.Records == nil {
		deps.Records = testRecords()
	}
	return httpapi.NewServer(ing, fakeReadiness{ready: true}, deps).Handler()
}

func TestPublicHealthAndReady(t *testing.T) {
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{})
	if rec := doReq(t, h, "GET", "/healthz", "", nil); rec.Code != 200 {
		t.Fatalf("healthz=%d", rec.Code)
	}
	if rec := doReq(t, h, "GET", "/readyz", "", nil); rec.Code != 200 {
		t.Fatalf("readyz=%d", rec.Code)
	}
}

func TestEventsRequiresAuthAndRole(t *testing.T) {
	ing := &fakeIngestor{}
	h := newTestServer(t, ing, httpapi.Deps{})
	body := []byte(`{"id":"evt-1","kind":"auth","severity":2,"message":"m"}`)
	if rec := doReq(t, h, "POST", "/v1/events", "", body); rec.Code != 401 {
		t.Fatalf("no auth=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/events", "reader-token", body); rec.Code != 403 {
		t.Fatalf("reader=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/events", "operator-token", body); rec.Code != 200 {
		t.Fatalf("operator=%d body=%s", rec.Code, rec.Body.String())
	}
	if ing.calls != 1 {
		t.Fatalf("calls=%d", ing.calls)
	}
}

func TestEventsStrictJSONStillApplies(t *testing.T) {
	ing := &fakeIngestor{}
	h := newTestServer(t, ing, httpapi.Deps{})
	cases := []struct {
		body string
		want int
	}{
		{`{"id":"a","kind":"auth","severity":1,"message":"m","role":"administrator"}`, 400},
		{`{"id":"a","kind":"auth","severity":11,"message":"m"}`, 422},
		{`{broken`, 400},
	}
	for _, tc := range cases {
		rec := doReq(t, h, "POST", "/v1/events", "operator-token", []byte(tc.body))
		if rec.Code != tc.want {
			t.Fatalf("body=%s code=%d want %d", tc.body, rec.Code, tc.want)
		}
	}
	if ing.calls != 0 {
		t.Fatalf("ingestor called %d times on bad input", ing.calls)
	}
}

func artifactFixture(t *testing.T) *tools.ArtifactReader {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "alpha.txt"), []byte("lab06 fixture alpha\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r, err := tools.NewArtifactReader(dir, tools.DefaultMaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close() })
	return r
}

func TestReadArtifactAllowedForReader(t *testing.T) {
	artifacts := artifactFixture(t)
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Artifacts: artifacts})
	rec := doReq(t, h, "POST", "/v1/tools/read_artifact", "reader-token", []byte(`{"path":"alpha.txt"}`))
	if rec.Code != 200 {
		t.Fatalf("read=%d body=%s", rec.Code, rec.Body.String())
	}
}

func TestHashArtifactDeniedForReader(t *testing.T) {
	artifacts := artifactFixture(t)
	hasher, err := tools.NewHashArtifact(artifacts, tools.MaxHashTimeout)
	if err != nil {
		t.Fatal(err)
	}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Artifacts: artifacts, Hasher: hasher})
	rec := doReq(t, h, "POST", "/v1/tools/hash_artifact", "reader-token", []byte(`{"path":"alpha.txt"}`))
	if rec.Code != 403 {
		t.Fatalf("hash reader=%d", rec.Code)
	}
}

func TestApprovalFullCycleAndRepeat(t *testing.T) {
	approvals := authn.NewApprovalStore()
	reviews := &tools.ReviewLog{}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Approvals: approvals, Reviews: reviews})

	createBody := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", createBody)
	if rec.Code != 201 {
		t.Fatalf("create=%d body=%s", rec.Code, rec.Body.String())
	}
	var created struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatal(err)
	}

	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "operator-token", []byte(`{}`)); rec.Code != 403 {
		t.Fatalf("operator confirm=%d", rec.Code)
	}
	if rec := doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`)); rec.Code != 200 {
		t.Fatalf("admin confirm=%d body=%s", rec.Code, rec.Body.String())
	}

	execBody := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", execBody); rec.Code != 200 {
		t.Fatalf("execute=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", execBody); rec.Code != 409 {
		t.Fatalf("repeat=%d", rec.Code)
	}
	if len(reviews.Snapshot()) != 1 {
		t.Fatalf("reviews=%d", len(reviews.Snapshot()))
	}
}

func TestApprovalChangedArgumentsRejected(t *testing.T) {
	approvals := authn.NewApprovalStore()
	reviews := &tools.ReviewLog{}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Approvals: approvals, Reviews: reviews})
	createBody := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", createBody)
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`))

	changed := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"false_positive"}}`)
	if rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", changed); rec.Code != 403 {
		t.Fatalf("changed args=%d", rec.Code)
	}
	if len(reviews.Snapshot()) != 0 {
		t.Fatal("changed args must not create review effect")
	}
}

func TestApprovalConcurrentUseOnlyOneSucceeds(t *testing.T) {
	approvals := authn.NewApprovalStore()
	reviews := &tools.ReviewLog{}
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{Approvals: approvals, Reviews: reviews})
	createBody := []byte(`{"tool":"mark_reviewed","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)
	rec := doReq(t, h, "POST", "/v1/approvals", "operator-token", createBody)
	var created struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &created)
	doReq(t, h, "POST", "/v1/approvals/"+created.ID+"/confirm", "admin-token", []byte(`{}`))
	execBody := []byte(`{"approval_id":"` + created.ID + `","arguments":{"event_id":"evt-007","resolution_code":"investigated"}}`)

	var wg sync.WaitGroup
	codes := make(chan int, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec := doReq(t, h, "POST", "/v1/tools/mark_reviewed", "operator-token", execBody)
			codes <- rec.Code
		}()
	}
	wg.Wait()
	close(codes)
	ok, conflict := 0, 0
	for c := range codes {
		switch c {
		case 200:
			ok++
		case 409:
			conflict++
		default:
			t.Fatalf("unexpected code %d", c)
		}
	}
	if ok != 1 || conflict != 1 {
		t.Fatalf("ok=%d conflict=%d", ok, conflict)
	}
	if len(reviews.Snapshot()) != 1 {
		t.Fatalf("reviews=%d", len(reviews.Snapshot()))
	}
}

func TestIngestorFailureReturns500(t *testing.T) {
	ing := &fakeIngestor{err: errors.New("boom")}
	h := newTestServer(t, ing, httpapi.Deps{})
	body := []byte(`{"id":"a","kind":"auth","severity":1,"message":"m"}`)
	rec := doReq(t, h, "POST", "/v1/events", "operator-token", body)
	if rec.Code != 500 {
		t.Fatalf("code=%d", rec.Code)
	}
}
EOF

cat > internal/httpapi/live_test.go <<'EOF'
package httpapi_test

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"example.org/auguard/internal/httpapi"
)

func liveCode(t *testing.T, ts *httptest.Server, method, path, token string, body []byte) int {
	t.Helper()
	req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, resp.Body)
	return resp.StatusCode
}

func TestServerLiveCodes(t *testing.T) {
	h := newTestServer(t, &fakeIngestor{}, httpapi.Deps{})
	ts := httptest.NewServer(h)
	defer ts.Close()

	valid := []byte(`{"id":"evt-1","kind":"auth","severity":2,"message":"m"}`)
	checks := []struct {
		name   string
		method string
		path   string
		token  string
		body   []byte
		want   int
	}{
		{"healthz", "GET", "/healthz", "", nil, 200},
		{"readyz", "GET", "/readyz", "", nil, 200},
		{"events_no_auth", "POST", "/v1/events", "", valid, 401},
		{"events_reader", "POST", "/v1/events", "reader-token", valid, 403},
		{"events_operator", "POST", "/v1/events", "operator-token", valid, 200},
		{"not_found", "GET", "/nope", "", nil, 404},
	}
	for _, c := range checks {
		got := liveCode(t, ts, c.method, c.path, c.token, c.body)
		fmt.Printf("%s=%d\n", c.name, got)
		if got != c.want {
			t.Fatalf("%s=%d want %d", c.name, got, c.want)
		}
	}
}
EOF

cat > tokens.example.json <<'EOF'
{
  "tokens": [
    {"actor_id": "student-reader", "role": "reader", "token_file": "/home/student/.config/au_guard/reader.token"},
    {"actor_id": "student-operator", "role": "operator", "token_file": "/home/student/.config/au_guard/operator.token"},
    {"actor_id": "course-admin", "role": "administrator", "token_file": "/home/student/.config/au_guard/admin.token"}
  ]
}
EOF

python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/httpapi/decode_test.go")
if p.exists():
    s = p.read_text()
    # decodeEvent signature unchanged; no patch needed.
    p.write_text(s)
PY

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab09
bash scripts/check.sh > evidence/lab09/check.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./internal/authn ./internal/policy ./internal/tools ./internal/httpapi \
  > evidence/lab09/race.txt 2>&1
go test ./internal/httpapi -run TestServerLiveCodes -v > evidence/lab09/http-live.txt 2>&1
go test ./internal/authn ./internal/policy ./internal/tools -v > evidence/lab09/security-tests.txt 2>&1

TOKEN_DIR="$HOME/.config/au_guard_lab09"
rm -rf "$TOKEN_DIR"
./bin/au-guard token init --out-dir "$TOKEN_DIR" > evidence/lab09/token-init.txt 2>&1
chmod 700 "$TOKEN_DIR"
chmod 600 "$TOKEN_DIR"/tokens.json "$TOKEN_DIR"/*.token
cat evidence/lab09/token-init.txt

git add -A
git commit -m "lab09: add authentication roles and approval controls"
git tag lab09
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab09
fi
echo "ЛР9 готова: тег lab09"