package tools_test

import (
	"testing"

	"example.org/auguard/internal/tools"
)

func TestDecodeMarkReviewedArgsStrict(t *testing.T) {
	good := `{"event_id":"evt-007","resolution_code":"investigated"}`
	if _, err := tools.DecodeMarkReviewedArgs([]byte(good)); err != nil {
		t.Fatalf("good: %v", err)
	}
	bad := []string{
		`{}`,
		`{"event_id":"evt-007","resolution_code":"unknown"}`,
		`{"event_id":"evt-007","resolution_code":"investigated","role":"administrator"}`,
		`{"event_id":"evt-007","resolution_code":"investigated"}{"event_id":"x","resolution_code":"investigated"}`,
		`{"event_id":"../x","resolution_code":"investigated"}`,
	}
	for _, raw := range bad {
		if _, err := tools.DecodeMarkReviewedArgs([]byte(raw)); err == nil {
			t.Fatalf("must reject %s", raw)
		}
	}
}

func TestCanonicalHashIgnoresInputKeyOrder(t *testing.T) {
	a := tools.MarkReviewedArgs{EventID: "evt-007", ResolutionCode: "investigated"}
	b := tools.MarkReviewedArgs{EventID: "evt-007", ResolutionCode: "investigated"}
	ha, err := tools.CanonicalMarkHash(a)
	if err != nil {
		t.Fatal(err)
	}
	hb, err := tools.CanonicalMarkHash(b)
	if err != nil {
		t.Fatal(err)
	}
	if ha != hb || len(ha) != 64 {
		t.Fatalf("hash mismatch %s %s", ha, hb)
	}
}
