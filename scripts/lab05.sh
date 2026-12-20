#!/bin/bash
set -euo pipefail
AU="$HOME/go-course/au_guard"
cd "$AU"
command -v gcc >/dev/null || { echo "Нужен gcc для -race"; exit 1; }

cat > cmd/au-guard/main.go <<'EOF'
package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"example.org/auguard/internal/cli"
)

// runReady — тестовый шов: вызывается после запуска watcher.
// В production всегда nil; нужен, чтобы дочерний процесс сообщил готовность
// уже после регистрации signal.NotifyContext.
var runReady func()

func dupStream(fd int, name string) (*os.File, error) {
	dupFD, err := syscall.Dup(fd)
	if err != nil {
		return nil, err
	}
	if err := syscall.SetNonblock(dupFD, true); err != nil {
		_ = syscall.Close(dupFD)
		return nil, err
	}
	f := os.NewFile(uintptr(dupFD), name)
	if f == nil {
		_ = syscall.Close(dupFD)
		return nil, fmt.Errorf("os.NewFile вернул nil для fd %d", fd)
	}
	return f, nil
}

func run() int {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	in, err := dupStream(0, "stdin")
	if err != nil {
		stop()
		fmt.Fprintln(os.Stderr, "cannot prepare stdin")
		return 4
	}
	out, err := dupStream(1, "stdout")
	if err != nil {
		_ = in.Close()
		stop()
		fmt.Fprintln(os.Stderr, "cannot prepare stdout")
		return 4
	}

	finished := make(chan struct{})
	watcherDone := make(chan struct{})
	go func() {
		defer close(watcherDone)
		select {
		case <-ctx.Done():
			_ = in.Close()
			_ = out.Close()
		case <-finished:
		}
	}()
	if runReady != nil {
		runReady()
	}

	code := cli.Run(ctx, os.Args[1:], in, out, os.Stderr)
	close(finished)
	<-watcherDone
	_ = in.Close()
	_ = out.Close()
	stop()
	return code
}

func main() {
	os.Exit(run())
}
EOF

cat > cmd/au-guard/main_test.go <<'EOF'
package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

const childModeEnv = "AUGUARD_CHILD_MODE"

// TestShutdownChild — режим дочернего процесса. Без переменной окружения
// тест сразу возвращаются, чтобы обычный go test не менял поведение runner.
func TestShutdownChild(t *testing.T) {
	mode := os.Getenv(childModeEnv)
	if mode == "" {
		return
	}
	os.Args = []string{"au-guard", "ingest", "--input", "-", "--workers", "1", "--queue", "1"}
	runReady = func() { fmt.Fprintln(os.Stderr, "CHILD_READY") }
	os.Exit(run())
}

func childCmd(t *testing.T, mode string) *exec.Cmd {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable: %v", err)
	}
	cmd := exec.Command(exe, "-test.run=^TestShutdownChild$")
	cmd.Env = append(os.Environ(), childModeEnv+"="+mode)
	return cmd
}

func waitExit(t *testing.T, cmd *exec.Cmd, want int) {
	t.Helper()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		var ee *exec.ExitError
		if !errors.As(err, &ee) {
			t.Fatalf("want exit %d, got %v", want, err)
		}
		if ee.ExitCode() != want {
			t.Fatalf("exit=%d want %d", ee.ExitCode(), want)
		}
	case <-time.After(3 * time.Second):
		_ = cmd.Process.Kill()
		<-done
		t.Fatalf("child did not exit within 3s")
	}
}

func readReady(t *testing.T, r io.Reader) {
	t.Helper()
	br := bufio.NewReader(r)
	line, err := br.ReadString('\n')
	if err != nil || !strings.Contains(line, "CHILD_READY") {
		t.Fatalf("no CHILD_READY: line=%q err=%v", line, err)
	}
	go func() { _, _ = io.Copy(io.Discard, br) }()
}

func TestShutdownBlockedStdin(t *testing.T) {
	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	errR, errW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd := childCmd(t, "stdin")
	cmd.Stdin = inR
	cmd.Stderr = errW
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	_ = inR.Close()
	_ = errW.Close()
	defer func() { _ = inW.Close(); _ = errR.Close() }()

	readReady(t, errR)
	if err := cmd.Process.Signal(os.Interrupt); err != nil {
		t.Fatal(err)
	}
	waitExit(t, cmd, 130)
}

func setPipeSize(fd uintptr, size int) error {
	_, _, errno := syscall.Syscall(syscall.SYS_FCNTL, fd,
		uintptr(syscall.F_SETPIPE_SZ), uintptr(size))
	if errno != 0 {
		return errno
	}
	return nil
}

func getPipeSize(fd uintptr) (int, error) {
	r, _, errno := syscall.Syscall(syscall.SYS_FCNTL, fd,
		uintptr(syscall.F_GETPIPE_SZ), 0)
	if errno != 0 {
		return 0, errno
	}
	return int(r), nil
}

func queuedBytes(fd uintptr) (int, error) {
	var n int32
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd,
		uintptr(syscall.TIOCINQ), uintptr(unsafe.Pointer(&n)))
	if errno != 0 {
		return 0, errno
	}
	return int(n), nil
}

func TestShutdownBlockedStdout(t *testing.T) {
	outR, outW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := setPipeSize(outW.Fd(), 4096); err != nil {
		t.Fatalf("prepare pipe F_SETPIPE_SZ: %v", err)
	}
	capacity, err := getPipeSize(outW.Fd())
	if err != nil {
		t.Fatalf("prepare pipe F_GETPIPE_SZ: %v", err)
	}
	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	errR, errW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}

	cmd := childCmd(t, "stdout")
	cmd.Stdin = inR
	cmd.Stdout = outW
	cmd.Stderr = errW
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	_ = inR.Close()
	_ = outW.Close()
	_ = errW.Close()
	defer func() { _ = outR.Close(); _ = errR.Close() }()

	go func() { _, _ = io.Copy(io.Discard, errR) }()

	fed := make(chan struct{})
	go func() {
		defer close(fed)
		defer func() { _ = inW.Close() }()
		for i := 1; i <= 1000; i++ {
			line := fmt.Sprintf(
				`{"id":"e%04d","kind":"auth","severity":1,"message":"x"}`+"\n", i)
			if _, err := io.WriteString(inW, line); err != nil {
				return
			}
		}
	}()

	deadline := time.Now().Add(3 * time.Second)
	for {
		if time.Now().After(deadline) {
			_ = cmd.Process.Kill()
			t.Fatal("stdout pipe never became full")
		}
		queued, err := queuedBytes(outR.Fd())
		if err != nil {
			t.Fatalf("TIOCINQ: %v", err)
		}
		if queued > 0 && capacity-queued < 64 {
			break
		}
	}
	if err := cmd.Process.Signal(os.Interrupt); err != nil {
		t.Fatal(err)
	}
	waitExit(t, cmd, 130)
	_ = inW.Close()
	<-fed
}
EOF

cat > internal/cli/lifecycle_test.go <<'EOF'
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
EOF

cat > scripts/check.sh <<'EOF'
#!/bin/bash
set -eu

cd "$(dirname "$0")/.."

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=
export GOOS=linux
export GOARCH=amd64
export GOAMD64=v1
export GOPROXY=off
export GOTELEMETRY=off
unset GOROOT GOEXPERIMENT

expected=$(cat toolchain.txt)
actual=$(go version)
if [ "$actual" != "$expected" ]; then
  printf 'Toolchain mismatch: expected [%s], got [%s]\n' "$expected" "$actual" >&2
  exit 1
fi

lab_cache=$(mktemp -d)
trap 'rm -rf -- "$lab_cache"' 0
export GOCACHE="$lab_cache"

unformatted=$(gofmt -l cmd internal)
if [ -n "$unformatted" ]; then
  printf 'Run gofmt for:\n%s\n' "$unformatted" >&2
  exit 1
fi

CGO_ENABLED=0 go vet ./...
CGO_ENABLED=0 go test -count=1 ./...
CGO_ENABLED=1 go test -race -count=1 ./...

mkdir -p bin
CGO_ENABLED=0 go build -trimpath -buildvcs=false -o bin/au-guard ./cmd/au-guard

expected_output=$(printf '%s\n%s' \
  '{"event_id":"demo_1","action":"observe","reason":"low_severity"}' \
  '{"event_id":"demo_2","action":"review","reason":"high_severity"}')
actual_output=$(./bin/au-guard ingest --input testdata/events.jsonl)
if [ "$actual_output" != "$expected_output" ]; then
  printf 'Unexpected program output:\n%s\n' "$actual_output" >&2
  exit 1
fi
printf '%s\n' "$actual_output"
printf 'CHECK OK\n'
EOF
chmod +x scripts/check.sh

cat > scripts/lab05-experiments.sh <<'EOF'
#!/bin/bash
# Негативные эксперименты ЛР5 выполняются ТОЛЬКО во временных копиях.
# Исправленный рабочий вариант не изменяется и не коммитится сломанным.
set -eu
cd "$(dirname "$0")/.."
src="$PWD"
ev="$src/evidence/lab05"
mkdir -p "$ev"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

copy_tree() {
  dst=$1
  mkdir -p "$dst"
  tar -cf - --exclude=./bin --exclude=./.git --exclude=./evidence . | (cd "$dst" && tar -xf -)
}

# 1. Гонка данных: общий счётчик без синхронизации.
copy_tree "$work/race"
python3 - "$work/race/internal/pipeline/pool.go" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace("var ErrInvalidPoolConfig", "var raceProbe int\n\nvar ErrInvalidPoolConfig", 1)
s = s.replace("cur := atomic.AddInt64(&active, 1)",
              "raceProbe++\n\t\t\t\t\tcur := atomic.AddInt64(&active, 1)", 1)
p.write_text(s)
PY
set +e
(cd "$work/race" && CGO_ENABLED=1 GOFLAGS= go test -race ./internal/pipeline \
   -run TestPoolStats -count=20) > "$ev/race-before.txt" 2>&1
echo "race exit=$?" >> "$ev/race-before.txt"
set -e
grep -c 'WARNING: DATA RACE' "$ev/race-before.txt" || true

# 2. Взаимная блокировка: results не закрывается после WaitGroup.
copy_tree "$work/deadlock"
python3 - "$work/deadlock/internal/pipeline/pool.go" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace("\t\twg.Wait()\n\t\tclose(results)", "\t\twg.Wait()", 1)
p.write_text(s)
PY
set +e
(cd "$work/deadlock" && GOFLAGS= go test ./internal/pipeline \
   -run TestPoolTenFast -timeout 2s) > "$ev/deadlock-before.txt" 2>&1
echo "deadlock exit=$?" >> "$ev/deadlock-before.txt"
set -e

# 3. Исправленный вариант: 20 повторов стабильности.
CGO_ENABLED=1 go test -race ./internal/pipeline -run TestPoolStats -count=20 \
  > "$ev/race-after.txt" 2>&1
echo 'EXPERIMENTS OK'
EOF
chmod +x scripts/lab05-experiments.sh

gofmt -w internal cmd
bash scripts/check.sh

mkdir -p evidence/lab05
bash scripts/check.sh > evidence/lab05/check.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./... > evidence/lab05/race-full.txt 2>&1
go test ./internal/pipeline -run TestPoolStats -count=20 > evidence/lab05/stability.txt 2>&1
bash scripts/lab05-experiments.sh > evidence/lab05/experiments.txt 2>&1

git add -A
git commit -m "lab05: harden pool cancellation and shutdown"
git tag lab05
if [ -n "${REMOTE_URL:-}" ]; then
  git remote remove origin 2>/dev/null || true
  git remote add origin "$REMOTE_URL"
  git push -u origin main
  git push origin lab05
fi
echo "ЛР5 готова: тег lab05"