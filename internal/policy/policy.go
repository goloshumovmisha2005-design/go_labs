package policy

import "example.org/auguard/internal/authn"

type Tool string

const (
	ReadArtifact Tool = "read_artifact"
	HashArtifact Tool = "hash_artifact"
	MarkReviewed Tool = "mark_reviewed"
)

func CanIngest(p authn.Principal) bool {
	return p.Role == authn.Operator || p.Role == authn.Administrator
}

func CanInvoke(p authn.Principal, tool Tool) bool {
	switch tool {
	case ReadArtifact:
		return p.Role == authn.Reader || p.Role == authn.Operator || p.Role == authn.Administrator
	case HashArtifact:
		return p.Role == authn.Operator || p.Role == authn.Administrator
	case MarkReviewed:
		return false
	default:
		return false
	}
}

func CanRequestApproval(p authn.Principal, tool Tool) bool {
	return p.Role == authn.Operator && tool == MarkReviewed
}

func CanConfirm(p authn.Principal) bool {
	return p.Role == authn.Administrator
}
