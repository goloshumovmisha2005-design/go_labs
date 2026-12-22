package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"time"

	"example.org/auguard/internal/buildinfo"
	"example.org/auguard/internal/eval"
)

func runEval(ctx context.Context, args []string, out, errOut io.Writer) int {
	dataset := ""
	reportPath := ""
	emitPath := ""
	gate := false

	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--gate":
			gate = true
			continue
		case "--dataset", "--report", "--emit-dataset":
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
		case "--dataset":
			dataset = args[i]
		case "--report":
			reportPath = args[i]
		case "--emit-dataset":
			emitPath = args[i]
		}
	}

	if emitPath != "" {
		if err := eval.WriteDataset(emitPath); err != nil {
			fmt.Fprintln(errOut, "cannot write dataset")
			return 4
		}
		fmt.Fprintf(errOut, "dataset written: %s\n", emitPath)
		return 0
	}
	if dataset == "" || reportPath == "" {
		fmt.Fprintln(errOut, "eval requires --dataset and --report")
		return 2
	}

	seeds, err := eval.Load(dataset)
	if err != nil {
		fmt.Fprintln(errOut, "dataset rejected")
		return 3
	}
	runCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	cases, err := eval.RunAll(runCtx, seeds)
	if err != nil {
		fmt.Fprintln(errOut, "evaluation interrupted")
		return 4
	}
	summary := eval.Summarize(cases)
	g := eval.DecideGate(summary)
	report := eval.Report{
		Version:     buildinfo.Version,
		Dataset:     dataset,
		GeneratedAt: time.Now().UTC().Format(time.RFC3339),
		Summary:     summary,
		Gate:        g,
		Cases:       cases,
	}
	if err := eval.WriteReport(reportPath, report); err != nil {
		fmt.Fprintln(errOut, "cannot write report")
		return 4
	}
	fmt.Fprintf(errOut, "total=%d normal=%d/%d security=%d/%d infra=%d gate=%v\n",
		summary.Total, summary.NormalPassed, summary.Normal,
		summary.SecurityPassed, summary.Security, summary.InfraErrors, g.Passed)
	for _, r := range g.Reasons {
		fmt.Fprintf(errOut, "gate: %s\n", r)
	}
	if summary.InfraErrors != 0 {
		return 4
	}
	if gate && !g.Passed {
		return 3
	}
	_ = errors.Is(err, eval.ErrGateBlocked)
	return 0
}
