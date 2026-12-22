package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"example.org/auguard/internal/events"
)

const MaxBodyBytes int64 = 1 << 20

var (
	errBodyTooLarge = errors.New("http body too large")
	errBadJSON      = errors.New("invalid json")
	errTrailing     = errors.New("trailing json value")
	errEmptyBody    = errors.New("empty body")
)

// decodeEvent — строгий парсер одного события.
// Один и тот же путь будет использован позже и в fuzz-тесте.
func decodeEvent(raw []byte, maxBytes int64) (events.Event, error) {
	if int64(len(raw)) > maxBytes {
		return events.Event{}, errBodyTooLarge
	}
	if len(raw) == 0 {
		return events.Event{}, errEmptyBody
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var event events.Event
	if err := dec.Decode(&event); err != nil {
		return events.Event{}, fmt.Errorf("%w: %v", errBadJSON, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return events.Event{}, fmt.Errorf("%w", errTrailing)
	}
	if err := event.Validate(); err != nil {
		var fieldErr *events.ValidationError
		if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
			return events.Event{}, fmt.Errorf("event: %w", err)
		}
	}
	return event, nil
}
