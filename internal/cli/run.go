package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/buildinfo"
	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/httpapi"
	"example.org/auguard/internal/observe"
	"example.org/auguard/internal/pipeline"
	"example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

func Run(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 {
		usage(errOut)
		return 2
	}
	switch args[0] {
	case "ingest":
		return runIngest(ctx, args[1:], in, out, errOut)
	case "serve":
		return runServe(ctx, args[1:], errOut)
	case "token":
		return runToken(args[1:], out, errOut)
	case "version":
		return runVersion(out)
	case "agent":
		return runAgent(ctx, args[1:], out, errOut)
	case "eval":
		return runEval(ctx, args[1:], out, errOut)
	default:
		usage(errOut)
		return 2
	}
}

func usage(errOut io.Writer) {
	fmt.Fprintln(errOut, "usage: au-guard ingest [--input -|FILE] [--workers N] [--queue N] [--max-events N] [--timeout D] [--hash-timeout D]")
	fmt.Fprintln(errOut, "usage: au-guard serve [--addr 127.0.0.1:PORT] --tokens-file PATH [--artifact-root DIR] [--db PATH] [--debug-addr 127.0.0.1:6060]")
	fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
	fmt.Fprintln(errOut, "usage: au-guard version")
	fmt.Fprintln(errOut, "usage: au-guard agent --fixture PATH [--case ID] [--max-steps 6] [--trace PATH] [--artifact-root DIR] [--db PATH]")
	fmt.Fprintln(errOut, "usage: au-guard eval --dataset PATH --report PATH [--gate] | --emit-dataset PATH")
}

func runVersion(out io.Writer) int {
	enc := json.NewEncoder(out)
	if err := enc.Encode(map[string]string{
		"version":  buildinfo.Version,
		"revision": buildinfo.Revision,
		"go":       runtime.Version(),
		"platform": runtime.GOOS + "/" + runtime.GOARCH,
	}); err != nil {
		return 4
	}
	return 0
}

func runIngest(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	cfg := config.Default()
	input := "-"
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch arg {
		case "--input", "--workers", "--queue", "--max-events", "--timeout", "--hash-timeout":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", arg)
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", arg)
			return 2
		}
		i++
		val := args[i]
		switch arg {
		case "--input":
			input = val
		case "--workers":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid workers")
				return 2
			}
			cfg.Workers = n
		case "--queue":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid queue")
				return 2
			}
			cfg.Queue = n
		case "--max-events":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid max-events")
				return 2
			}
			cfg.MaxEvents = n
		case "--timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid timeout")
				return 2
			}
			cfg.Timeout = d
		case "--hash-timeout":
			d, err := time.ParseDuration(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid hash timeout")
				return 2
			}
			cfg.HashTimeout = d
		}
	}
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	runCtx, cancel := context.WithTimeout(ctx, cfg.Timeout)
	defer cancel()

	source := in
	if input != "-" {
		f, err := os.Open(input)
		if err != nil {
			fmt.Fprintln(errOut, "cannot open input")
			return 4
		}
		defer f.Close()
		source = f
	}

	src := pipeline.NewJSONLSource(source, cfg.MaxLineBytes, cfg.MaxEvents)
	enc := json.NewEncoder(out)
	stats, err := pipeline.Process(runCtx, src, pipeline.RuleHandler{},
		cfg.Workers, cfg.Queue,
		func(d events.Decision) error { return enc.Encode(d) })
	fmt.Fprintf(errOut, "read=%d succeeded=%d rejected=%d failed=%d\n",
		stats.Read, stats.Succeeded, stats.Rejected, stats.Failed)
	if err != nil {
		return classify(runCtx, err, errOut, "process")
	}
	return 0
}

type ruleIngestor struct{}

func (ruleIngestor) Ingest(ctx context.Context, e events.Event) (events.Decision, error) {
	return pipeline.RuleHandler{}.Handle(ctx, e)
}

func runServe(ctx context.Context, args []string, errOut io.Writer) int {
	addr := "127.0.0.1:8080"
	tokensFile := ""
	artifactRoot := "var/artifacts"
	dbPath := "var/state.db"
	debugAddr := ""
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--addr", "--tokens-file", "--artifact-root", "--db", "--debug-addr":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", args[i])
			return 2
		}
		i++
		switch args[i-1] {
		case "--addr":
			addr = args[i]
		case "--tokens-file":
			tokensFile = args[i]
		case "--artifact-root":
			artifactRoot = args[i]
		case "--db":
			dbPath = args[i]
		case "--debug-addr":
			debugAddr = args[i]
		}
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" {
		fmt.Fprintln(errOut, "serve addr must be 127.0.0.1:PORT")
		return 2
	}
	if err := observe.ValidateDebugAddr(debugAddr); err != nil {
		fmt.Fprintln(errOut, "debug addr must be 127.0.0.1:6060 or empty")
		return 2
	}
	if tokensFile == "" {
		fmt.Fprintln(errOut, "serve requires --tokens-file")
		return 2
	}
	cfg := config.Default()
	if err := cfg.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	wd, err := os.Getwd()
	if err != nil {
		fmt.Fprintln(errOut, "cannot determine checkout root")
		return 4
	}
	records, err := authn.LoadTokens(tokensFile, wd)
	if err != nil {
		fmt.Fprintln(errOut, "tokens configuration rejected")
		return 4
	}
	artifacts, err := tools.NewArtifactReader(artifactRoot, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(errOut, "artifact root unavailable")
		return 4
	}
	defer artifacts.Close()
	hasher, err := tools.NewHashArtifact(artifacts, cfg.HashTimeout)
	if err != nil {
		fmt.Fprintln(errOut, "hash configuration invalid")
		return 2
	}
	openCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	st, err := store.Open(openCtx, dbPath)
	cancel()
	if err != nil {
		fmt.Fprintln(errOut, "store unavailable")
		return 4
	}
	defer st.Close()

	server := httpapi.NewServer(ruleIngestor{}, st, httpapi.Deps{
		Logger:    observe.NewLogger(os.Stderr),
		Records:   records,
		Artifacts: artifacts,
		Hasher:    hasher,
		Store:     st,
	})
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           server.Handler(),
		ReadTimeout:       2 * time.Second,
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      5 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    httpapi.MaxHeaderBytes,
		BaseContext: func(_ net.Listener) context.Context {
			return ctx
		},
	}
	var debugServer *http.Server
	debugErrCh := make(chan error, 1)
	if debugAddr != "" {
		debugServer = &http.Server{
			Addr:              debugAddr,
			Handler:           observe.DebugHandler(),
			ReadHeaderTimeout: 2 * time.Second,
			ReadTimeout:       5 * time.Second,
			WriteTimeout:      30 * time.Second,
			IdleTimeout:       30 * time.Second,
			MaxHeaderBytes:    8 << 10,
		}
		go func() { debugErrCh <- debugServer.ListenAndServe() }()
	}

	errCh := make(chan error, 1)
	go func() { errCh <- httpServer.ListenAndServe() }()

	code := 0
	select {
	case err := <-errCh:
		if !errors.Is(err, http.ErrServerClosed) {
			fmt.Fprintln(errOut, "serve failed")
			code = 4
		}
	case err := <-debugErrCh:
		if !errors.Is(err, http.ErrServerClosed) {
			fmt.Fprintln(errOut, "debug listener failed")
			code = 4
		}
	case <-ctx.Done():
	}

	shutdownCtx, stopShutdown := context.WithTimeout(context.Background(), 5*time.Second)
	defer stopShutdown()
	if debugServer != nil {
		_ = debugServer.Shutdown(shutdownCtx)
	}
	if err := httpServer.Shutdown(shutdownCtx); err != nil && code == 0 {
		fmt.Fprintln(errOut, "shutdown failed")
		code = 4
	}
	return code
}

func runToken(args []string, out, errOut io.Writer) int {
	if len(args) == 0 || args[0] != "init" {
		fmt.Fprintln(errOut, "usage: au-guard token init --out-dir DIR")
		return 2
	}
	outDir := ""
	for i := 1; i < len(args); i++ {
		if args[i] != "--out-dir" {
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintln(errOut, "missing value for --out-dir")
			return 2
		}
		i++
		outDir = args[i]
	}
	if outDir == "" {
		fmt.Fprintln(errOut, "missing --out-dir")
		return 2
	}
	res, err := authn.InitTokens(outDir)
	if err != nil {
		fmt.Fprintln(errOut, "token init failed")
		return 4
	}
	fmt.Fprintf(out, "tokens_json=%s\n", res.TokensJSON)
	for actor, path := range res.Files {
		fmt.Fprintf(out, "actor=%s token_file=%s\n", actor, path)
	}
	return 0
}

func classify(ctx context.Context, err error, errOut io.Writer, stage string) int {
	if errors.Is(err, context.DeadlineExceeded) {
		fmt.Fprintln(errOut, "deadline exceeded")
		return 5
	}
	if errors.Is(err, context.Canceled) {
		fmt.Fprintln(errOut, "canceled")
		return 130
	}
	if ctxErr := ctx.Err(); ctxErr != nil {
		if errors.Is(ctxErr, context.DeadlineExceeded) {
			fmt.Fprintln(errOut, "deadline exceeded")
			return 5
		}
		fmt.Fprintln(errOut, "canceled")
		return 130
	}
	if errors.Is(err, pipeline.ErrInvalidPoolConfig) {
		fmt.Fprintln(errOut, "invalid config")
		return 2
	}
	if errors.Is(err, events.ErrInvalidEvent) ||
		errors.Is(err, pipeline.ErrRejected) ||
		errors.Is(err, pipeline.ErrTrailingJSON) ||
		errors.Is(err, pipeline.ErrLineTooLong) ||
		errors.Is(err, pipeline.ErrEmptyLine) ||
		errors.Is(err, pipeline.ErrMaxEvents) {
		fmt.Fprintf(errOut, "%s: invalid data\n", stage)
		return 3
	}
	var syntaxErr *json.SyntaxError
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &syntaxErr) || errors.As(err, &typeErr) ||
		strings.Contains(err.Error(), "json: unknown field") {
		fmt.Fprintf(errOut, "%s: invalid json\n", stage)
		return 3
	}
	fmt.Fprintf(errOut, "%s: infrastructure error\n", stage)
	return 4
}
