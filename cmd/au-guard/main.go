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
