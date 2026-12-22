package cli_test

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
)

func TestHashTimeoutFlagCannotExceedTwoSeconds(t *testing.T) {
	for _, tc := range []struct {
		val  string
		want int
	}{
		{"100ms", 0},
		{"2s", 0},
		{"3s", 2},
		{"0s", 2},
		{"-1s", 2},
		{"abc", 2},
	} {
		var out, errOut bytes.Buffer
		code := cli.Run(context.Background(),
			[]string{"ingest", "--hash-timeout", tc.val},
			strings.NewReader(""), &out, &errOut)
		if code != tc.want {
			t.Fatalf("hash-timeout=%s code=%d want %d (stderr=%q)",
				tc.val, code, tc.want, errOut.String())
		}
		if out.Len() != 0 {
			t.Fatalf("stdout must stay clean, got %q", out.String())
		}
	}
}
