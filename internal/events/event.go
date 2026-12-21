package events

import (
	"strings"
	"unicode/utf8"
)

type Event struct {
	ID       string `json:"id"`
	Kind     string `json:"kind"`
	Severity int    `json:"severity"`
	Message  string `json:"message"`
	Artifact string `json:"artifact,omitempty"`
}

func (e Event) Validate() error {
	if len(e.ID) < 1 || len(e.ID) > 64 {
		return &ValidationError{Field: "id"}
	}
	for i := 0; i < len(e.ID); i++ {
		c := e.ID[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return &ValidationError{Field: "id"}
		}
	}
	switch e.Kind {
	case "auth", "file", "process":
	default:
		return &ValidationError{Field: "kind"}
	}
	if e.Severity < 0 || e.Severity > 10 {
		return &ValidationError{Field: "severity"}
	}
	if !utf8.ValidString(e.Message) || len(e.Message) > 4096 {
		return &ValidationError{Field: "message"}
	}
	if e.Artifact != "" {
		if len(e.Artifact) > 256 {
			return &ValidationError{Field: "artifact"}
		}
		if strings.HasPrefix(e.Artifact, "/") {
			return &ValidationError{Field: "artifact"}
		}
		if strings.ContainsAny(e.Artifact, "\\\x00") {
			return &ValidationError{Field: "artifact"}
		}
		for _, part := range strings.Split(e.Artifact, "/") {
			if part == ".." {
				return &ValidationError{Field: "artifact"}
			}
		}
	}
	return nil
}
