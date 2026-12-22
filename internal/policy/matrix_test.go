package policy_test

import (
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/policy"
)

// TestRoleToolMatrix — полная матрица, включая неизвестные роль и tool.
func TestRoleToolMatrix(t *testing.T) {
	roles := []authn.Role{authn.Reader, authn.Operator, authn.Administrator, authn.Role("owner")}
	tools := []policy.Tool{policy.ReadArtifact, policy.HashArtifact, policy.MarkReviewed, policy.Tool("shell")}
	allow := map[authn.Role]map[policy.Tool]bool{
		authn.Reader:        {policy.ReadArtifact: true},
		authn.Operator:      {policy.ReadArtifact: true, policy.HashArtifact: true},
		authn.Administrator: {policy.ReadArtifact: true, policy.HashArtifact: true},
	}
	for _, role := range roles {
		for _, tool := range tools {
			name := string(role) + "_" + string(tool)
			t.Run(name, func(t *testing.T) {
				p := authn.Principal{ActorID: "a", Role: role}
				want := allow[role][tool]
				if got := policy.CanInvoke(p, tool); got != want {
					t.Fatalf("CanInvoke(%s,%s)=%v want %v", role, tool, got, want)
				}
			})
		}
	}
}

func TestIngestMatrix(t *testing.T) {
	cases := map[authn.Role]bool{
		authn.Reader: false, authn.Operator: true,
		authn.Administrator: true, authn.Role("owner"): false,
	}
	for role, want := range cases {
		t.Run(string(role), func(t *testing.T) {
			if got := policy.CanIngest(authn.Principal{Role: role}); got != want {
				t.Fatalf("CanIngest(%s)=%v want %v", role, got, want)
			}
		})
	}
}
