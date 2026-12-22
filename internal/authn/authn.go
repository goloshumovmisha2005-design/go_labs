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
