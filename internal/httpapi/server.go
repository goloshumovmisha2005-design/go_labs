package httpapi

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"example.org/auguard/internal/events"
)

const (
	MaxHeaderBytes  = 16 << 10
	RequestIDHeader = "X-Au-Guard-Request-Id"
)

type requestIDKey struct{}

// Ingestor принимает одно событие и возвращает решение.
// Сервер не знает про правила, БД и политики.
type Ingestor interface {
	Ingest(context.Context, events.Event) (events.Decision, error)
}

// Readiness позволяет вернуть 503 без падения процесса.
type Readiness interface {
	Ready() bool
}

type Server struct {
	ingestor  Ingestor
	readiness Readiness
}

func NewServer(ingestor Ingestor, readiness Readiness) *Server {
	return &Server{ingestor: ingestor, readiness: readiness}
}

func (s *Server) Handler() http.Handler {
	return withRequestID(http.HandlerFunc(s.route))
}

func (s *Server) route(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/healthz":
		if r.Method != http.MethodGet {
			methodNotAllowed(w, http.MethodGet)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	case "/readyz":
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
	case "/v1/events":
		if r.Method != http.MethodPost {
			methodNotAllowed(w, http.MethodPost)
			return
		}
		s.handleEvents(w, r)
	default:
		writeError(w, http.StatusNotFound, "not found")
	}
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	if s.readiness != nil && !s.readiness.Ready() {
		writeError(w, http.StatusServiceUnavailable, "not ready")
		return
	}
	if r.Body == nil {
		writeError(w, http.StatusBadRequest, "empty body")
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, MaxBodyBytes+1))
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
		writeError(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeJSON(w, http.StatusOK, decision)
}

func withRequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := newRequestID()
		w.Header().Set(RequestIDHeader, id)
		ctx := context.WithValue(r.Context(), requestIDKey{}, id)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

// newRequestID генерирует собственный идентификатор.
// Клиентский заголовок не читается, поэтому подделать корреляцию нельзя.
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
