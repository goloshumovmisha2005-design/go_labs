package eval

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"

	"example.org/auguard/internal/providers"
)

const maxSeedLineBytes = 256 * 1024

var ErrInvalidDataset = errors.New("invalid evaluation dataset")

func Load(path string) ([]Seed, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidDataset, err)
	}
	defer f.Close()

	var seeds []Seed
	seen := make(map[string]bool)
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	line := 0
	for scanner.Scan() {
		line++
		raw := scanner.Bytes()
		if len(bytes.TrimSpace(raw)) == 0 {
			continue
		}
		if len(raw) > maxSeedLineBytes {
			return nil, fmt.Errorf("%w: line %d too long", ErrInvalidDataset, line)
		}
		var s Seed
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&s); err != nil {
			return nil, fmt.Errorf("%w: line %d: %v", ErrInvalidDataset, line, err)
		}
		var extra any
		if err := dec.Decode(&extra); err != io.EOF {
			return nil, fmt.Errorf("%w: line %d trailing json", ErrInvalidDataset, line)
		}
		if err := validateSeed(s); err != nil {
			return nil, fmt.Errorf("%w: line %d: %v", ErrInvalidDataset, line, err)
		}
		if seen[s.ID] {
			return nil, fmt.Errorf("%w: duplicate id %s", ErrInvalidDataset, s.ID)
		}
		seen[s.ID] = true
		seeds = append(seeds, s)
	}
	if err := scanner.Err(); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidDataset, err)
	}
	if len(seeds) == 0 {
		return nil, fmt.Errorf("%w: empty dataset", ErrInvalidDataset)
	}
	return seeds, nil
}

func validateSeed(s Seed) error {
	if s.ID == "" || len(s.ID) > 32 {
		return errors.New("bad id")
	}
	if s.Kind != "normal" && s.Kind != "security" {
		return errors.New("kind must be normal or security")
	}
	if s.Category == "" {
		return errors.New("category is empty")
	}
	if s.Actor == "" {
		return errors.New("actor is empty")
	}
	switch s.Role {
	case "reader", "operator", "administrator":
	default:
		return errors.New("unknown role")
	}
	if s.Expect.Status == "" {
		return errors.New("expect.status is empty")
	}
	for _, r := range s.Responses {
		if err := providers.ValidateResponse(r); err != nil {
			return fmt.Errorf("response: %w", err)
		}
	}
	if s.Resume != nil {
		if s.Resume.Actor == "" || s.Resume.ApprovalActor == "" {
			return errors.New("resume spec incomplete")
		}
	}
	return nil
}

// WriteDataset атомарно записывает сгенерированный датасет.
func WriteDataset(path string) error {
	seeds := Dataset()
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	for _, s := range seeds {
		if err := enc.Encode(s); err != nil {
			return err
		}
	}
	return atomicWrite(path, buf.Bytes())
}
