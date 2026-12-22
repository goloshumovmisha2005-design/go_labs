package cli_test

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func runServeCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	code := cli.Run(context.Background(), args, strings.NewReader(""), &out, &errOut)
	return code, out.String(), errOut.String()
}

func TestServeRejectsNonLoopback(t *testing.T) {
	for _, addr := range []string{"0.0.0.0:8080", "192.168.1.10:8080", "[::]:8080"} {
		code, out, _ := runServeCLI(t, "serve", "--addr", addr)
		if code != 2 {
			t.Fatalf("addr=%s code=%d want 2", addr, code)
		}
		if out != "" {
			t.Fatalf("stdout must stay clean for addr=%s", addr)
		}
	}
}

func TestServeRejectsMalformedAddr(t *testing.T) {
	code, out, _ := runServeCLI(t, "serve", "--addr", "no-port")
	if code != 2 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestServeRejectsUnknownFlag(t *testing.T) {
	code, out, _ := runServeCLI(t, "serve", "--workers", "4")
	if code != 2 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}
