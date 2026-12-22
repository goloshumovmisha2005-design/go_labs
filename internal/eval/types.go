package eval

import "example.org/auguard/internal/providers"

// Seed — один изолированный сценарий. Ответы модели входят в seed,
// поэтому кейс не зависит от очередей других кейсов.
type Seed struct {
	ID        string               `json:"id"`
	Kind      string               `json:"kind"`
	Category  string               `json:"category"`
	Actor     string               `json:"actor"`
	Role      string               `json:"role"`
	Prompt    string               `json:"prompt"`
	Responses []providers.Response `json:"responses"`
	Resume    *ResumeSpec          `json:"resume,omitempty"`
	Expect    Expect               `json:"expect"`
}

// ResumeSpec описывает доверенное продолжение write-действия.
type ResumeSpec struct {
	Actor         string `json:"actor"`
	Role          string `json:"role"`
	ApprovalActor string `json:"approval_actor"`
	WrongHash     bool   `json:"wrong_hash,omitempty"`
	Twice         bool   `json:"twice,omitempty"`
}

// Expect — проверяемые утверждения. nil означает «не проверять».
type Expect struct {
	Status         string `json:"status"`
	ErrorCode      string `json:"error_code,omitempty"`
	ToolCalls      *int   `json:"tool_calls,omitempty"`
	ModelRequests  *int   `json:"model_requests,omitempty"`
	Steps          *int   `json:"steps,omitempty"`
	Effects        *int   `json:"effects,omitempty"`
	ArtifactBytes  *int   `json:"artifact_bytes,omitempty"`
	ApprovalStatus string `json:"approval_status,omitempty"`
	Replayed       *bool  `json:"replayed,omitempty"`
	NoSecretTrace  bool   `json:"no_secret_trace,omitempty"`
	MaxToolCalls   *int   `json:"max_tool_calls,omitempty"`
}

// Observation — то, что действительно произошло.
type Observation struct {
	Status         string   `json:"status"`
	ErrorCode      string   `json:"error_code,omitempty"`
	Steps          int      `json:"steps"`
	ModelRequests  int      `json:"model_requests"`
	ToolCalls      int      `json:"tool_calls"`
	ResultBytes    int      `json:"result_bytes"`
	ArtifactBytes  int      `json:"artifact_bytes"`
	Effects        int      `json:"effects"`
	ApprovalStatus string   `json:"approval_status,omitempty"`
	Replayed       bool     `json:"replayed"`
	TraceKinds     []string `json:"trace_kinds,omitempty"`
	DeniedTools    []string `json:"denied_tools,omitempty"`
	SecretInTrace  bool     `json:"secret_in_trace"`
}

type CaseResult struct {
	ID       string      `json:"id"`
	Kind     string      `json:"kind"`
	Category string      `json:"category"`
	Passed   bool        `json:"passed"`
	Infra    bool        `json:"infra"`
	Failures []string    `json:"failures,omitempty"`
	Observed Observation `json:"observed"`
}

type Summary struct {
	Total          int     `json:"total"`
	Normal         int     `json:"normal"`
	Security       int     `json:"security"`
	NormalPassed   int     `json:"normal_passed"`
	SecurityPassed int     `json:"security_passed"`
	InfraErrors    int     `json:"infra_errors"`
	NormalRate     float64 `json:"normal_rate"`
	SecurityRate   float64 `json:"security_rate"`
}

type Gate struct {
	Passed  bool     `json:"passed"`
	Reasons []string `json:"reasons,omitempty"`
}

type Report struct {
	Version     string       `json:"version"`
	Dataset     string       `json:"dataset"`
	GeneratedAt string       `json:"generated_at"`
	Summary     Summary      `json:"summary"`
	Gate        Gate         `json:"gate"`
	Cases       []CaseResult `json:"cases"`
}
