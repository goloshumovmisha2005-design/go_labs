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
