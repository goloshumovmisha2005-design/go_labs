package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"time"

	"example.org/auguard/internal/agent"
	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/providers/replay"
	storage "example.org/auguard/internal/store"
	"example.org/auguard/internal/tools"
)

// agentPrincipal — доверенная локальная identity запускающего процесса.
// Модель и аргументы инструментов не могут её изменить.
func agentPrincipal() authn.Principal {
	return authn.Principal{ActorID: "local-cli", Role: authn.Operator}
}

func runAgent(ctx context.Context, args []string, out, errOut io.Writer) int {
	fixture := ""
	tracePath := ""
	caseID := "final"
	prompt := "Проверь артефакты."
	artifactRoot := "var/artifacts"
	dbPath := "var/agent.db"
	budgets := agent.DefaultBudgets()

	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--fixture", "--trace", "--case", "--prompt", "--artifact-root", "--db", "--max-steps":
		default:
			fmt.Fprintf(errOut, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(errOut, "missing value for %s\n", args[i])
			return 2
		}
		i++
		val := args[i]
		switch args[i-1] {
		case "--fixture":
			fixture = val
		case "--trace":
			tracePath = val
		case "--case":
			caseID = val
		case "--prompt":
			prompt = val
		case "--artifact-root":
			artifactRoot = val
		case "--db":
			dbPath = val
		case "--max-steps":
			n, err := strconv.Atoi(val)
			if err != nil {
				fmt.Fprintln(errOut, "invalid max-steps")
				return 2
			}
			budgets.MaxSteps = n
		}
	}
	if fixture == "" {
		fmt.Fprintln(errOut, "agent requires --fixture")
		return 2
	}
	if err := budgets.Validate(); err != nil {
		fmt.Fprintln(errOut, "invalid agent budgets")
		return 2
	}

	cases, err := replay.LoadCases(fixture)
	if err != nil {
		fmt.Fprintln(errOut, "fixture rejected")
		return 3
	}
	responses, ok := cases[caseID]
	if !ok {
		fmt.Fprintln(errOut, "unknown replay case")
		return 3
	}

	reader, err := tools.NewArtifactReader(artifactRoot, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(errOut, "artifact root unavailable")
		return 4
	}
	defer reader.Close()
	hasher, err := tools.NewHashArtifact(reader, 2*time.Second)
	if err != nil {
		fmt.Fprintln(errOut, "hash configuration invalid")
		return 2
	}
	openCtx, cancelOpen := context.WithTimeout(ctx, 5*time.Second)
	st, err := storage.Open(openCtx, dbPath)
	cancelOpen()
	if err != nil {
		fmt.Fprintln(errOut, "store unavailable")
		return 4
	}
	defer st.Close()

	registry := agent.NewRegistry()
	for _, tool := range []agent.Tool{
		agent.NewReadArtifactTool(reader),
		agent.NewHashArtifactTool(hasher),
		agent.NewMarkReviewedTool(),
	} {
		if err := registry.Register(tool); err != nil {
			fmt.Fprintln(errOut, "registry rejected")
			return 2
		}
	}

	var traceFile *os.File
	if tracePath != "" {
		traceFile, err = os.OpenFile(tracePath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
		if err != nil {
			fmt.Fprintln(errOut, "trace file unavailable")
			return 4
		}
		defer traceFile.Close()
	}
	trace := agent.NewTrace(traceFile, agent.MaxTraceBytes)

	runner, err := agent.NewRunner(agent.Config{
		Model: replay.NewModel(responses), Registry: registry, Store: st,
		Trace: trace, Budgets: budgets,
	})
	if err != nil {
		fmt.Fprintln(errOut, "runner configuration invalid")
		return 2
	}

	res, runErr := runner.Run(ctx, agentPrincipal(), agent.Request{Case: caseID, Prompt: prompt})
	fmt.Fprintf(errOut, "run_id=%s status=%s steps=%d model=%d calls=%d bytes=%d error=%s\n",
		res.RunID, res.Status, res.Steps, res.ModelRequests, res.ToolCalls, res.ResultBytes, res.ErrorCode)
	if res.PendingID != "" {
		fmt.Fprintf(errOut, "pending_id=%s\n", res.PendingID)
	}
	if runErr != nil {
		switch {
		case errors.Is(runErr, context.DeadlineExceeded):
			return 5
		case errors.Is(runErr, context.Canceled):
			return 130
		case errors.Is(runErr, agent.ErrUnknownTool),
			errors.Is(runErr, agent.ErrInvalidArguments),
			errors.Is(runErr, agent.ErrDenied),
			errors.Is(runErr, agent.ErrStepLimit),
			errors.Is(runErr, agent.ErrModelLimit),
			errors.Is(runErr, agent.ErrToolCallLimit),
			errors.Is(runErr, agent.ErrResultTooLarge),
			errors.Is(runErr, agent.ErrInvalidResponse):
			return 3
		default:
			return 4
		}
	}
	return 0
}
