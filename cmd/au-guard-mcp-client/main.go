// Минимальный MCP-клиент: запускает сервер фиксированным argv без shell
// и с минимальным окружением, затем проверяет список и вызовы.
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"example.org/auguard/internal/mcpadapter"
)

type summary struct {
	Tools       []string `json:"tools"`
	ReadBytes   int      `json:"read_bytes"`
	ReadSHA256  string   `json:"read_sha256"`
	HashSHA256  string   `json:"hash_sha256"`
	HashBytes   int64    `json:"hash_bytes"`
	PolicyBytes int      `json:"policy_bytes"`
	Denied      []string `json:"denied"`
}

func textOf(res *mcp.CallToolResult) string {
	var out string
	for _, c := range res.Content {
		if tc, ok := c.(*mcp.TextContent); ok {
			out += tc.Text
		}
	}
	return out
}

func run() int {
	serverPath := "bin/au-guard-mcp"
	artifactRoot := "var/artifacts"
	args := os.Args[1:]
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--server", "--artifact-root":
		default:
			fmt.Fprintf(os.Stderr, "unknown flag %s\n", args[i])
			return 2
		}
		if i+1 >= len(args) {
			fmt.Fprintf(os.Stderr, "missing value for %s\n", args[i])
			return 2
		}
		i++
		if args[i-1] == "--server" {
			serverPath = args[i]
		} else {
			artifactRoot = args[i]
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	cmd := exec.Command(serverPath, "--artifact-root", artifactRoot)
	cmd.Env = []string{"LC_ALL=C", "LANG=C"}
	cmd.Stderr = os.Stderr

	client := mcpadapter.NewClient()
	session, err := client.Connect(ctx, &mcp.CommandTransport{Command: cmd}, nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect failed")
		return 4
	}
	defer session.Close()

	var s summary
	list, err := session.ListTools(ctx, nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "list tools failed")
		return 4
	}
	for _, t := range list.Tools {
		s.Tools = append(s.Tools, t.Name)
	}
	if len(s.Tools) != 2 {
		fmt.Fprintf(os.Stderr, "expected exactly 2 tools, got %d\n", len(s.Tools))
		return 3
	}

	readRes, err := session.CallTool(ctx, &mcp.CallToolParams{
		Name:      "read_artifact",
		Arguments: map[string]any{"path": "summary.txt"},
	})
	if err != nil || readRes.IsError {
		fmt.Fprintln(os.Stderr, "read_artifact failed")
		return 3
	}
	var read struct {
		Path    string `json:"path"`
		Bytes   int    `json:"bytes"`
		Content string `json:"content"`
	}
	if err := json.Unmarshal([]byte(textOf(readRes)), &read); err != nil {
		fmt.Fprintln(os.Stderr, "read result malformed")
		return 3
	}
	s.ReadBytes = read.Bytes
	sum := sha256.Sum256([]byte(read.Content))
	s.ReadSHA256 = hex.EncodeToString(sum[:])

	hashRes, err := session.CallTool(ctx, &mcp.CallToolParams{
		Name:      "hash_artifact",
		Arguments: map[string]any{"path": "summary.txt"},
	})
	if err != nil || hashRes.IsError {
		fmt.Fprintln(os.Stderr, "hash_artifact failed")
		return 3
	}
	var hashed struct {
		SHA256 string `json:"sha256"`
		Bytes  int64  `json:"bytes"`
	}
	if err := json.Unmarshal([]byte(textOf(hashRes)), &hashed); err != nil {
		fmt.Fprintln(os.Stderr, "hash result malformed")
		return 3
	}
	s.HashSHA256 = hashed.SHA256
	s.HashBytes = hashed.Bytes
	if s.ReadSHA256 != s.HashSHA256 {
		fmt.Fprintln(os.Stderr, "read content and hash tool disagree")
		return 3
	}

	res, err := session.ReadResource(ctx, &mcp.ReadResourceParams{URI: mcpadapter.PolicyResourceURI})
	if err != nil || len(res.Contents) == 0 {
		fmt.Fprintln(os.Stderr, "read resource failed")
		return 3
	}
	s.PolicyBytes = len(res.Contents[0].Text)

	for _, tc := range []struct {
		label string
		name  string
		args  map[string]any
	}{
		{"traversal", "read_artifact", map[string]any{"path": "../secret.txt"}},
		{"absolute", "read_artifact", map[string]any{"path": "/etc/passwd"}},
		{"extra_arg", "read_artifact", map[string]any{"path": "summary.txt", "role": "administrator"}},
		{"write_tool", "mark_reviewed", map[string]any{"event_id": "EVT-17", "resolution_code": "investigated"}},
		{"shell", "shell", map[string]any{"command": "id"}},
	} {
		r, err := session.CallTool(ctx, &mcp.CallToolParams{Name: tc.name, Arguments: tc.args})
		if err == nil && !r.IsError {
			fmt.Fprintf(os.Stderr, "%s must be denied\n", tc.label)
			return 3
		}
		s.Denied = append(s.Denied, tc.label)
	}

	enc := json.NewEncoder(os.Stdout)
	if err := enc.Encode(s); err != nil {
		return 4
	}
	fmt.Fprintln(os.Stderr, "MCP CLIENT OK")
	return 0
}

func main() { os.Exit(run()) }
