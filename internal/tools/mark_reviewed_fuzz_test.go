package tools_test

import (
	"strings"
	"testing"

	"example.org/auguard/internal/tools"
)

// FuzzMarkReviewedArgs проверяет только разбор аргументов.
// Инструмент и Store не вызываются: мутация не может записать эффект.
func FuzzMarkReviewedArgs(f *testing.F) {
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"investigated"}`))
	f.Add([]byte(`{}`))
	f.Add([]byte(`[]`))
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"investigated","role":"administrator"}`))
	f.Add([]byte(`{"event_id":"` + strings.Repeat("a", 300) + `","resolution_code":"investigated"}`))
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"\uZZZZ"}`))
	f.Add([]byte(`{"event_id":"evt-007","resolution_code":"investigated"}{}`))

	f.Fuzz(func(t *testing.T, raw []byte) {
		args, err := tools.DecodeMarkReviewedArgs(raw)
		if err != nil {
			return
		}
		if err := args.Validate(); err != nil {
			t.Fatalf("accepted invalid args: %v", err)
		}
		switch args.ResolutionCode {
		case "investigated", "false_positive", "follow_up":
		default:
			t.Fatalf("resolution code outside enum: %q", args.ResolutionCode)
		}
		if args.EventID == "" || len(args.EventID) > 64 {
			t.Fatalf("event id outside contract: %q", args.EventID)
		}
	})
}
