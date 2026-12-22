package cli_test

import (
	"bytes"
	"context"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"example.org/auguard/internal/cli"
)

type trackedReader struct {
	*strings.Reader
	closed bool
}

func (r *trackedReader) Close() error { r.closed = true; return nil }

type trackedWriter struct {
	bytes.Buffer
	closed bool
}

func (w *trackedWriter) Close() error { w.closed = true; return nil }

type errReader struct{ err error }

func (r errReader) Read([]byte) (int, error) { return 0, r.err }

func TestRunCancelledContextReturns130(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	r := &trackedReader{Reader: strings.NewReader("")}
	w := &trackedWriter{}
	var e bytes.Buffer
	if code := cli.Run(ctx, []string{"ingest"}, r, w, &e); code != 130 {
		t.Fatalf("code=%d want 130", code)
	}
	if r.closed || w.closed {
		t.Fatal("Run must not close borrowed streams")
	}
}

func TestRunExpiredDeadlineReturns5(t *testing.T) {
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
	defer cancel()
	r := &trackedReader{Reader: strings.NewReader("")}
	w := &trackedWriter{}
	var e bytes.Buffer
	if code := cli.Run(ctx, []string{"ingest"}, r, w, &e); code != 5 {
		t.Fatalf("code=%d want 5", code)
	}
	if r.closed || w.closed {
		t.Fatal("Run must not close borrowed streams")
	}
}

func TestRunSourceErrorClassification(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want int
	}{
		{io.ErrUnexpectedEOF, 4},
		{errors.New("disk failure"), 4},
		{context.Canceled, 130},
		{context.DeadlineExceeded, 5},
	} {
		var out, errOut bytes.Buffer
		code := cli.Run(context.Background(), []string{"ingest"},
			errReader{tc.err}, &out, &errOut)
		if code != tc.want {
			t.Fatalf("err=%v code=%d want %d", tc.err, code, tc.want)
		}
		if out.Len() != 0 {
			t.Fatalf("stdout must stay clean, got %q", out.String())
		}
	}
}
