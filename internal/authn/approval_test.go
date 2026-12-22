package authn

import (
	"errors"
	"testing"
	"time"
)

func TestApprovalBindingAndOneUse(t *testing.T) {
	s := NewApprovalStore()
	now := time.Unix(1000, 0)
	s.now = func() time.Time { return now }

	a, err := s.Create("op-1", "mark_reviewed", "evt-11", "hash-A", 2*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	admin := Principal{ActorID: "admin-2", Role: Administrator}
	if err := s.Confirm(a.ID, Principal{ActorID: "op-1", Role: Administrator}); !errors.Is(err, ErrApprovalForbidden) {
		t.Fatalf("same actor confirm: %v", err)
	}
	if err := s.Confirm(a.ID, admin); err != nil {
		t.Fatalf("confirm: %v", err)
	}
	if err := s.Confirm(a.ID, admin); !errors.Is(err, ErrApprovalConflict) {
		t.Fatalf("repeat confirm: %v", err)
	}

	operator := Principal{ActorID: "op-1", Role: Operator}
	cases := []struct {
		name               string
		actor              Principal
		tool, target, hash string
		want               error
	}{
		{"wrong_actor", Principal{ActorID: "op-2", Role: Operator}, "mark_reviewed", "evt-11", "hash-A", ErrApprovalForbidden},
		{"wrong_tool", operator, "hash_artifact", "evt-11", "hash-A", ErrApprovalForbidden},
		{"wrong_target", operator, "mark_reviewed", "evt-12", "hash-A", ErrApprovalForbidden},
		{"wrong_hash", operator, "mark_reviewed", "evt-11", "hash-B", ErrApprovalForbidden},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := s.Consume(a.ID, tc.actor, tc.tool, tc.target, tc.hash)
			if !errors.Is(err, tc.want) {
				t.Fatalf("err=%v want %v", err, tc.want)
			}
			got, _ := s.Get(a.ID)
			if got.Status == "consumed" {
				t.Fatal("approval must not be consumed on denied binding")
			}
		})
	}

	if err := s.Consume(a.ID, operator, "mark_reviewed", "evt-11", "hash-A"); err != nil {
		t.Fatalf("consume: %v", err)
	}
	if err := s.Consume(a.ID, operator, "mark_reviewed", "evt-11", "hash-A"); !errors.Is(err, ErrApprovalConflict) {
		t.Fatalf("repeat consume: %v", err)
	}
}

func TestApprovalExpiry(t *testing.T) {
	s := NewApprovalStore()
	now := time.Unix(1000, 0)
	s.now = func() time.Time { return now }
	a, err := s.Create("op-1", "mark_reviewed", "evt-11", "hash-A", time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	now = now.Add(2 * time.Minute)
	admin := Principal{ActorID: "admin-2", Role: Administrator}
	if err := s.Confirm(a.ID, admin); !errors.Is(err, ErrApprovalExpired) {
		t.Fatalf("expired confirm: %v", err)
	}
	got, _ := s.Get(a.ID)
	if got.Status != "expired" {
		t.Fatalf("status=%s", got.Status)
	}
}
