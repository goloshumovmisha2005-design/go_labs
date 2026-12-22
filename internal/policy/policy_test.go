package policy_test

import (
	"testing"

	"example.org/auguard/internal/authn"
	"example.org/auguard/internal/policy"
)

func TestCanInvokeMatrix(t *testing.T) {
	cases := []struct {
		name  string
		role  authn.Role
		tool  policy.Tool
		allow bool
	}{
		{"reader_read", authn.Reader, policy.ReadArtifact, true},
		{"reader_hash", authn.Reader, policy.HashArtifact, false},
		{"reader_mark", authn.Reader, policy.MarkReviewed, false},
		{"operator_read", authn.Operator, policy.ReadArtifact, true},
		{"operator_hash", authn.Operator, policy.HashArtifact, true},
		{"operator_mark_direct", authn.Operator, policy.MarkReviewed, false},
		{"admin_read", authn.Administrator, policy.ReadArtifact, true},
		{"admin_hash", authn.Administrator, policy.HashArtifact, true},
		{"admin_mark_direct", authn.Administrator, policy.MarkReviewed, false},
		{"unknown_role", authn.Role("owner"), policy.ReadArtifact, false},
		{"unknown_tool", authn.Operator, policy.Tool("shell"), false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			p := authn.Principal{ActorID: "a", Role: tc.role}
			if got := policy.CanInvoke(p, tc.tool); got != tc.allow {
				t.Fatalf("CanInvoke(%s,%s)=%v want %v", tc.role, tc.tool, got, tc.allow)
			}
		})
	}
}

func TestApprovalAndConfirmRoles(t *testing.T) {
	operator := authn.Principal{ActorID: "op", Role: authn.Operator}
	admin := authn.Principal{ActorID: "admin", Role: authn.Administrator}
	reader := authn.Principal{ActorID: "reader", Role: authn.Reader}
	if !policy.CanRequestApproval(operator, policy.MarkReviewed) {
		t.Fatal("operator must request mark approval")
	}
	if policy.CanRequestApproval(admin, policy.MarkReviewed) {
		t.Fatal("admin must not request mark approval")
	}
	if policy.CanRequestApproval(reader, policy.MarkReviewed) {
		t.Fatal("reader must not request mark approval")
	}
	if !policy.CanConfirm(admin) {
		t.Fatal("admin must confirm")
	}
	if policy.CanConfirm(operator) || policy.CanConfirm(reader) {
		t.Fatal("only admin confirms")
	}
}

func TestCanIngest(t *testing.T) {
	if policy.CanIngest(authn.Principal{Role: authn.Reader}) {
		t.Fatal("reader cannot ingest")
	}
	if !policy.CanIngest(authn.Principal{Role: authn.Operator}) {
		t.Fatal("operator can ingest")
	}
	if !policy.CanIngest(authn.Principal{Role: authn.Administrator}) {
		t.Fatal("admin can ingest")
	}
}
