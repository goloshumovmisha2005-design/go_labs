package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	"example.org/auguard/internal/config"
	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func Run(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 || args[0] != "ingest" {
		fmt.Fprintln(errOut, "usage: au-guard ingest [--input -|FILE] [--workers N] [--queue N] [--max-events N] [--timeout D] [--hash-timeout D]")
		return 2
	}
	cfg := config.Default()
	input := "-"
	for i := 1; i < len(args); i++ {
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

	var source io.Reader = in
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
