package cli_test

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func TestServeRejectsUnsafeDebugAddr(t *testing.T) {
	for _, addr := range []string{"0.0.0.0:6060", "127.0.0.1:9999", "192.168.0.1:6060"} {
		var out, errOut bytes.Buffer
		code := cli.Run(context.Background(),
			[]string{"serve", "--addr", "127.0.0.1:18099", "--debug-addr", addr},
			strings.NewReader(""), &out, &errOut)
		if code != 2 {
			t.Fatalf("debug-addr=%s code=%d want 2", addr, code)
		}
		if out.Len() != 0 {
			t.Fatalf("stdout must stay clean, got %q", out.String())
		}
	}
}
