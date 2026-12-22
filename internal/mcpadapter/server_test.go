package mcpadapter_test

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/mcpadapter"
)

// TestMCPSessionOverMemory проверяет тот же Backend через настоящий
// MCP-клиент и сервер, соединённые парой транспортов в памяти.
func TestMCPSessionOverMemory(t *testing.T) {
	f := newFixture(t, authn.Operator)
	server := mcpadapter.NewServer()
	if err := f.backend.Register(server); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	clientTransport, serverTransport := mcp.NewInMemoryTransports()
	serverSession, err := server.Connect(ctx, serverTransport, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer serverSession.Close()

	client := mcpadapter.NewClient()
	session, err := client.Connect(ctx, clientTransport, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()

	list, err := session.ListTools(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(list.Tools) != 2 {
		t.Fatalf("ListTools=%d want 2", len(list.Tools))
	}

	res, err := session.CallTool(ctx, &mcp.CallToolParams{
		Name:      "read_artifact",
		Arguments: map[string]any{"path": "summary.txt"},
	})
	if err != nil || res.IsError {
		t.Fatalf("read failed: err=%v", err)
	}

	denied, err := session.CallTool(ctx, &mcp.CallToolParams{
		Name:      "read_artifact",
		Arguments: map[string]any{"path": "../secret.txt"},
	})
	if err == nil && !denied.IsError {
		t.Fatal("traversal must be denied over MCP")
	}

	write, err := session.CallTool(ctx, &mcp.CallToolParams{
		Name:      "mark_reviewed",
		Arguments: map[string]any{"event_id": "EVT-17", "resolution_code": "investigated"},
	})
	if err == nil && !write.IsError {
		t.Fatal("write tool must not be callable over MCP")
	}

	rr, err := session.ReadResource(ctx, &mcp.ReadResourceParams{URI: mcpadapter.PolicyResourceURI})
	if err != nil || len(rr.Contents) == 0 {
		t.Fatalf("resource read failed: %v", err)
	}
	var doc map[string]any
	if err := json.Unmarshal([]byte(rr.Contents[0].Text), &doc); err != nil {
		t.Fatal(err)
	}
	if doc["write_tools_exposed"] != false {
		t.Fatal("policy document mismatch")
	}
}
