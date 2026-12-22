package authn_test

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"example.org/auguard/internal/authn"
)

// TestPrincipalComesFromTokenRecord: роль и actor берутся только из
// доверенной записи, а не из тела или заголовка запроса.
func TestPrincipalComesFromTokenRecord(t *testing.T) {
	records := []authn.TokenRecord{record("operator-1", authn.Operator, "op-token")}
	var seen authn.Principal
	handler := authn.Middleware(records, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p, ok := authn.FromContext(r.Context())
		if !ok {
			t.Error("principal missing")
		}
		seen = p
		w.WriteHeader(http.StatusOK)
	}))

	body := `{"role":"administrator","actor_id":"admin-1"}`
	req := httptest.NewRequest("POST", "/v1/events", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer op-token")
	req.Header.Set("X-Role", "administrator")
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("code=%d", rec.Code)
	}
	if seen.ActorID != "operator-1" || seen.Role != authn.Operator {
		t.Fatalf("principal=%+v", seen)
	}
}

func TestMissingPrincipalFailsClosed(t *testing.T) {
	records := []authn.TokenRecord{record("operator-1", authn.Operator, "op-token")}
	called := false
	handler := authn.Middleware(records, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		called = true
		w.WriteHeader(http.StatusOK)
	}))
	for _, header := range []string{"", "Bearer wrong", "Basic op-token", "Bearer "} {
		req := httptest.NewRequest("POST", "/v1/events", nil)
		if header != "" {
			req.Header.Set("Authorization", header)
		}
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("header=%q code=%d", header, rec.Code)
		}
	}
	if called {
		t.Fatal("downstream handler must not run without a principal")
	}
}
