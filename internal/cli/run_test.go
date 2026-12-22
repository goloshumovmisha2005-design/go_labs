package cli_test

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/cli"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func runCLI(t *testing.T, input string, args ...string) (int, string, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	code := cli.Run(context.Background(), args, strings.NewReader(input), &out, &errOut)
	return code, out.String(), errOut.String()
}

const twoValid = `{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}
{"id":"demo_2","kind":"file","severity":7,"message":"fixture"}
`

func TestTwoValidEvents(t *testing.T) {
	code, out, errOut := runCLI(t, twoValid, "ingest")
	if code != 0 {
		t.Fatalf("code=%d err=%s", code, errOut)
	}
	want := `{"event_id":"demo_1","action":"observe","reason":"low_severity"}
{"event_id":"demo_2","action":"review","reason":"high_severity"}
`
	if out != want {
		t.Fatalf("out=%q want %q", out, want)
	}
	if errOut != "read=2 succeeded=2 rejected=0 failed=0\n" {
		t.Fatalf("stderr stats expected, got %q", errOut)
	}
}

func TestEmptyInput(t *testing.T) {
	code, out, _ := runCLI(t, "", "ingest")
	if code != 0 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestUnknownField(t *testing.T) {
	code, out, errOut := runCLI(t, `{"id":"x","kind":"auth","severity":1,"message":"m","role":"admin"}`+"\n", "ingest")
	if code != 3 || out != "" || errOut == "" {
		t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
	}
}

func TestBrokenJSON(t *testing.T) {
	code, out, _ := runCLI(t, "{not json}\n", "ingest")
	if code != 3 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestTwoObjectsOneLine(t *testing.T) {
	code, out, _ := runCLI(t, `{"id":"a","kind":"auth","severity":1,"message":"m"}{"id":"b","kind":"auth","severity":1,"message":"m"}`+"\n", "ingest")
	if code != 3 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestSeverity11(t *testing.T) {
	code, out, _ := runCLI(t, `{"id":"a","kind":"auth","severity":11,"message":"m"}`+"\n", "ingest")
	if code != 3 || out != "" {
		t.Fatalf("code=%d out=%q", code, out)
	}
}

func TestLineBoundary(t *testing.T) {
	prefix := `{"id":"a","kind":"auth","severity":1,"message":"`
	suffix := `"}`
	base := len(prefix) + len(suffix)
	okLine := prefix + strings.Repeat("a", 65536-base) + suffix
	if len(okLine) != 65536 {
		t.Fatalf("ok line len=%d", len(okLine))
	}
	src := pipeline.NewJSONLSource(strings.NewReader(okLine+"\n"), 65536, 1000)
	_, err := src.Next(context.Background())
	if err == nil || errors.Is(err, pipeline.ErrLineTooLong) {
		t.Fatalf("65536 must reach parsing: err=%v", err)
	}
	if !errors.Is(err, events.ErrInvalidEvent) {
		t.Fatalf("65536 must fail on domain validation: err=%v", err)
	}
	badLine := prefix + strings.Repeat("a", 65537-base) + suffix
	src = pipeline.NewJSONLSource(strings.NewReader(badLine+"\n"), 65536, 1000)
	_, err = src.Next(context.Background())
	if !errors.Is(err, pipeline.ErrLineTooLong) {
		t.Fatalf("65537 must fail with ErrLineTooLong: err=%v", err)
	}
}

func TestUnknownCommand(t *testing.T) {
	code, _, _ := runCLI(t, "", "frobnicate")
	if code != 2 {
		t.Fatalf("code=%d", code)
	}
}

func TestInvalidWorkers(t *testing.T) {
	code, _, _ := runCLI(t, "", "ingest", "--workers", "0")
	if code != 2 {
		t.Fatalf("code=%d", code)
	}
}

func TestMissingFile(t *testing.T) {
	code, _, errOut := runCLI(t, "", "ingest", "--input", "/no/such/file.jsonl")
	if code != 4 || errOut == "" {
		t.Fatalf("code=%d err=%q", code, errOut)
	}
}

func TestMaxEventsLimit(t *testing.T) {
	code, out, _ := runCLI(t, twoValid, "ingest", "--max-events", "1")
	if code != 3 {
		t.Fatalf("code=%d", code)
	}
	if !strings.Contains(out, `"event_id":"demo_1"`) || strings.Contains(out, "demo_2") {
		t.Fatalf("partial output expected, got %q", out)
	}
}

func TestPartialOutputOnBadSecondLine(t *testing.T) {
	input := `{"id":"demo_1","kind":"auth","severity":2,"message":"fixture"}
{broken}
`
	code, out, errOut := runCLI(t, input, "ingest")
	if code != 3 {
		t.Fatalf("code=%d", code)
	}
	if !strings.Contains(out, `"event_id":"demo_1"`) {
		t.Fatalf("first decision must remain, got %q", out)
	}
	if errOut == "" {
		t.Fatal("stderr must describe failure")
	}
}
