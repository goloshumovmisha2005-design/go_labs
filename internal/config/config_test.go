package config_test

import (
	"testing"
	"time"

	"example.org/auguard/internal/config"
)

func TestDefaultValid(t *testing.T) {
	if err := config.Default().Validate(); err != nil {
		t.Fatalf("default config must be valid: %v", err)
	}
}

func TestFieldRanges(t *testing.T) {
	cases := []struct {
		name    string
		mutate  func(*config.Config)
		wantErr bool
	}{
		{"workers min", func(c *config.Config) { c.Workers = 1 }, false},
		{"workers max", func(c *config.Config) { c.Workers = 16 }, false},
		{"workers below", func(c *config.Config) { c.Workers = 0 }, true},
		{"workers above", func(c *config.Config) { c.Workers = 17 }, true},
		{"queue min", func(c *config.Config) { c.Queue = 1 }, false},
		{"queue max", func(c *config.Config) { c.Queue = 64 }, false},
		{"queue below", func(c *config.Config) { c.Queue = 0 }, true},
		{"queue above", func(c *config.Config) { c.Queue = 65 }, true},
		{"maxline min", func(c *config.Config) { c.MaxLineBytes = 128 }, false},
		{"maxline max", func(c *config.Config) { c.MaxLineBytes = 65536 }, false},
		{"maxline below", func(c *config.Config) { c.MaxLineBytes = 127 }, true},
		{"maxline above", func(c *config.Config) { c.MaxLineBytes = 65537 }, true},
		{"maxevents min", func(c *config.Config) { c.MaxEvents = 1 }, false},
		{"maxevents max", func(c *config.Config) { c.MaxEvents = 1000 }, false},
		{"maxevents below", func(c *config.Config) { c.MaxEvents = 0 }, true},
		{"maxevents above", func(c *config.Config) { c.MaxEvents = 1001 }, true},
		{"timeout min", func(c *config.Config) { c.Timeout = 100 * time.Millisecond }, false},
		{"timeout max", func(c *config.Config) { c.Timeout = 30 * time.Second }, false},
		{"timeout below", func(c *config.Config) { c.Timeout = 99 * time.Millisecond }, true},
		{"timeout above", func(c *config.Config) { c.Timeout = 30*time.Second + time.Nanosecond }, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := config.Default()
			tc.mutate(&c)
			err := c.Validate()
			if tc.wantErr && err == nil {
				t.Fatal("want error, got nil")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("want valid, got %v", err)
			}
		})
	}
}
