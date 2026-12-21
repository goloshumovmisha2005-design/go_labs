package pipeline_test

import (
	"context"
	"errors"
	"io"
	"testing"

	"example.org/auguard/internal/events"
	"example.org/auguard/internal/pipeline"
)

func twoEvents() []events.Event {
	return []events.Event{
		{ID: "demo_1", Kind: "auth", Severity: 2, Message: "fixture"},
		{ID: "demo_2", Kind: "file", Severity: 7, Message: "fixture"},
	}
}

func TestSliceSourceOrderAndEOF(t *testing.T) {
	src := pipeline.NewSliceSource(twoEvents())
	ctx := context.Background()

	first, err := src.Next(ctx)
	if err != nil || first.ID != "demo_1" {
		t.Fatalf("first: got (%+v, %v)", first, err)
	}
	second, err := src.Next(ctx)
	if err != nil || second.ID != "demo_2" {
		t.Fatalf("second: got (%+v, %v)", second, err)
	}
	for i := 0; i < 2; i++ {
		if _, err := src.Next(ctx); !errors.Is(err, io.EOF) {
			t.Fatalf("call %d: want io.EOF, got %v", i+3, err)
		}
	}
}

func TestSliceSourceOwnsCopy(t *testing.T) {
	items := twoEvents()
	src := pipeline.NewSliceSource(items)
	items[0].ID = "mutated"

	got, err := src.Next(context.Background())
	if err != nil || got.ID != "demo_1" {
		t.Fatalf("source must keep own copy, got (%+v, %v)", got, err)
	}
}

func TestSliceSourceCancelledKeepsIndex(t *testing.T) {
	src := pipeline.NewSliceSource(twoEvents())

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := src.Next(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("want context.Canceled, got %v", err)
	}

	got, err := src.Next(context.Background())
	if err != nil || got.ID != "demo_1" {
		t.Fatalf("after cancel want demo_1, got (%+v, %v)", got, err)
	}
}
