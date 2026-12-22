package cli_test

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func TestVersionCommandIsPureJSON(t *testing.T) {
	var out, errOut bytes.Buffer
	code := cli.Run(context.Background(), []string{"version"}, strings.NewReader(""), &out, &errOut)
	if code != 0 {
		t.Fatalf("code=%d", code)
	}
	if errOut.Len() != 0 {
		t.Fatalf("stderr must be empty, got %q", errOut.String())
	}
	var v map[string]string
	if err := json.Unmarshal(out.Bytes(), &v); err != nil {
		t.Fatalf("version output is not JSON: %v", err)
	}
	for _, key := range []string{"version", "revision", "go", "platform"} {
		if v[key] == "" {
			t.Fatalf("missing %s", key)
		}
	}
}
