// MCP-сервер поверх stdio. stdout принадлежит JSON-RPC:
// ни один диагностический вывод не должен туда попасть.
package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"example.org/auguard/internal/agent"
	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/mcpadapter"
	"example.org/auguard/internal/tools"
)

func run() int {
	artifactRoot := "var/artifacts"
	args := os.Args[1:]
	for i := 0; i < len(args); i++ {
		if args[i] != "--artifact-root" {
			fmt.Fprintf(os.Stderr, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintln(os.Stderr, "missing value for --artifact-root")
			return 2
		}
		i++
		artifactRoot = args[i]
	}

	reader, err := tools.NewArtifactReader(artifactRoot, tools.DefaultMaxArtifactBytes)
	if err != nil {
		fmt.Fprintln(os.Stderr, "artifact root unavailable")
		return 4
	}
	defer reader.Close()
	hasher, err := tools.NewHashArtifact(reader, 2*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "hash configuration invalid")
		return 2
	}

	// Доверенная identity процесса. Клиент не может её выбрать.
	principal := authn.Principal{ActorID: "local-stdio", Role: authn.Operator}
	trace := agent.NewTrace(os.Stderr, agent.MaxTraceBytes)
	backend, err := mcpadapter.NewBackend(reader, hasher, principal, trace)
	if err != nil {
		fmt.Fprintln(os.Stderr, "backend configuration invalid")
		return 2
	}
	server := mcpadapter.NewServer()
	if err := backend.Register(server); err != nil {
		fmt.Fprintln(os.Stderr, "tool registration failed")
		return 2
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := server.Run(ctx, &mcp.StdioTransport{}); err != nil && ctx.Err() == nil {
		fmt.Fprintln(os.Stderr, "mcp session failed")
		return 4
	}
	return 0
}

func main() { os.Exit(run()) }
