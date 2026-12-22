package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"syscall"
	"time"
	"unsafe"
)

func setPipeSize(fd uintptr, size int) error {
	_, _, e := syscall.Syscall(syscall.SYS_FCNTL, fd, uintptr(syscall.F_SETPIPE_SZ), uintptr(size))
	if e != 0 {
		return e
	}
	return nil
}

func getPipeSize(fd uintptr) (int, error) {
	r, _, e := syscall.Syscall(syscall.SYS_FCNTL, fd, uintptr(syscall.F_GETPIPE_SZ), 0)
	if e != 0 {
		return 0, e
	}
	return int(r), nil
}

func queuedBytes(fd uintptr) (int, error) {
	var n int32
	_, _, e := syscall.Syscall(syscall.SYS_IOCTL, fd, uintptr(syscall.TIOCINQ), uintptr(unsafe.Pointer(&n)))
	if e != 0 {
		return 0, e
	}
	return int(n), nil
}

func exitCode(err error) int {
	if err == nil {
		return 0
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode()
	}
	return -1
}

func main() {
	bin := "./bin/au-guard"

	// deadline: --timeout 100ms with never-written stdin -> code 5 after ~100ms
	inR, inW, _ := os.Pipe()
	errR, errW, _ := os.Pipe()
	cmd := exec.Command(bin, "ingest", "--input", "-", "--timeout", "100ms")
	cmd.Stdin = inR
	cmd.Stderr = errW
	start := time.Now()
	_ = cmd.Start()
	inR.Close()
	errW.Close()
	go io.Copy(io.Discard, errR)
	err := cmd.Wait()
	fmt.Printf("deadline_ms=%d code=%d\n", time.Since(start).Milliseconds(), exitCode(err))
	inW.Close()
	errR.Close()

	// stdin blocked: SIGINT -> 130
	inR2, inW2, _ := os.Pipe()
	errR2, errW2, _ := os.Pipe()
	cmd2 := exec.Command(bin, "ingest", "--input", "-", "--workers", "1", "--queue", "1")
	cmd2.Stdin = inR2
	cmd2.Stderr = errW2
	_ = cmd2.Start()
	inR2.Close()
	errW2.Close()
	go io.Copy(io.Discard, errR2)
	time.Sleep(300 * time.Millisecond)
	sig := time.Now()
	_ = cmd2.Process.Signal(os.Interrupt)
	err2 := cmd2.Wait()
	fmt.Printf("stdin_exit=%d stdin_ms=%d\n", exitCode(err2), time.Since(sig).Milliseconds())
	inW2.Close()
	errR2.Close()

	// stdout full: feed events, wait until capacity-queued<64, SIGINT -> 130
	outR, outW, _ := os.Pipe()
	_ = setPipeSize(outW.Fd(), 4096)
	capacity, _ := getPipeSize(outW.Fd())
	inR3, inW3, _ := os.Pipe()
	errR3, errW3, _ := os.Pipe()
	cmd3 := exec.Command(bin, "ingest", "--input", "-", "--workers", "1", "--queue", "1")
	cmd3.Stdin = inR3
	cmd3.Stdout = outW
	cmd3.Stderr = errW3
	_ = cmd3.Start()
	inR3.Close()
	outW.Close()
	errW3.Close()
	go io.Copy(io.Discard, errR3)
	go func() {
		defer inW3.Close()
		for i := 1; i <= 1000; i++ {
			line := fmt.Sprintf("{\"id\":\"e%04d\",\"kind\":\"auth\",\"severity\":1,\"message\":\"x\"}\n", i)
			if _, e := io.WriteString(inW3, line); e != nil {
				return
			}
		}
	}()
	queued := 0
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		q, e := queuedBytes(outR.Fd())
		if e != nil {
			break
		}
		queued = q
		if q > 0 && capacity-q < 64 {
			break
		}
		time.Sleep(2 * time.Millisecond)
	}
	sig3 := time.Now()
	_ = cmd3.Process.Signal(os.Interrupt)
	err3 := cmd3.Wait()
	fmt.Printf("stdout_exit=%d stdout_ms=%d queued=%d capacity=%d\n", exitCode(err3), time.Since(sig3).Milliseconds(), queued, capacity)
	outR.Close()
	errR3.Close()
}
