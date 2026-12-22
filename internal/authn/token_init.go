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
