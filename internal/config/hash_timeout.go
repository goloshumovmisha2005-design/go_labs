package config

import (
	"fmt"
	"time"
)

// MaxHashTimeout — верхняя граница общего времени hash_artifact.
// CLI не может поднять её выше 2 секунд.
const MaxHashTimeout = 2 * time.Second

func (c Config) validateHashTimeout() error {
	if c.HashTimeout < 100*time.Millisecond || c.HashTimeout > MaxHashTimeout {
		return fmt.Errorf("config hash timeout: %w", ErrInvalidConfig)
	}
	return nil
}
