package config_test

import (
	"testing"
	"time"

	"example.org/auguard/internal/config"
)

func TestHashTimeoutBoundaries(t *testing.T) {
	cases := []struct {
		name    string
		d       time.Duration
		wantErr bool
	}{
		{"below", 99 * time.Millisecond, true},
		{"min", 100 * time.Millisecond, false},
		{"max", 2 * time.Second, false},
		{"above", 2*time.Second + time.Nanosecond, true},
		{"zero", 0, true},
		{"negative", -time.Second, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := config.Default()
			c.HashTimeout = tc.d
			err := c.Validate()
			if tc.wantErr && err == nil {
				t.Fatal("want error")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("want valid, got %v", err)
			}
		})
	}
}
