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
