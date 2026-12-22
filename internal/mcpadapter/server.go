package mcpadapter

import (
	"context"
	"encoding/json"

	"github.com/google/jsonschema-go/jsonschema"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// ServerName и ServerVersion.identify адаптер в MCP-рукопожатии.
const (
	ServerName    = "au-guard-mcp"
	ServerVersion = "0.16.0"
)

func errorResult(code string) *mcp.CallToolResult {
	return &mcp.CallToolResult{
		IsError: true,
		Content: []mcp.Content{&mcp.TextContent{Text: code}},
	}
}

// Register переносит allowlist Backend в MCP-сервер.
// Здесь нет собственной логики полномочий: всё решает Backend.
func (b *Backend) Register(s *mcp.Server) error {
	for _, info := range b.Tools() {
		var schema jsonschema.Schema
		if err := json.Unmarshal(info.InputSchema, &schema); err != nil {
			return err
		}
		name := info.Name
		s.AddTool(&mcp.Tool{
			Name:        name,
			Description: info.Description,
			InputSchema: &schema,
		}, func(ctx context.Context, req *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			raw, err := json.Marshal(req.Params.Arguments)
			if err != nil {
				return errorResult("invalid_arguments"), nil
			}
			out, err := b.CallTool(ctx, name, raw)
			if err != nil {
				return errorResult(errorCode(err)), nil
			}
			return &mcp.CallToolResult{
				Content: []mcp.Content{&mcp.TextContent{Text: string(out)}},
			}, nil
		})
	}
	s.AddResource(&mcp.Resource{
		URI:      PolicyResourceURI,
		Name:     "guard policy",
		MIMEType: "application/json",
	}, func(ctx context.Context, req *mcp.ReadResourceRequest) (*mcp.ReadResourceResult, error) {
		data, mime, err := b.ReadResource(ctx, req.Params.URI)
		if err != nil {
			return nil, mcp.ResourceNotFoundError(req.Params.URI)
		}
		return &mcp.ReadResourceResult{
			Contents: []*mcp.ResourceContents{{
				URI:      req.Params.URI,
				MIMEType: mime,
				Text:     string(data),
			}},
		}, nil
	})
	return nil
}

func NewServer() *mcp.Server {
	return mcp.NewServer(&mcp.Implementation{Name: ServerName, Version: ServerVersion}, nil)
}

func NewClient() *mcp.Client {
	return mcp.NewClient(&mcp.Implementation{Name: "au-guard-mcp-client", Version: ServerVersion}, nil)
}
