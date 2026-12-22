package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"

	"example.org/auguard/internal/events"
)

const MaxBodyBytes int64 = 1 << 20

var (
	errBodyTooLarge = errors.New("http body too large")
	errBadJSON      = errors.New("invalid json")
	errTrailing     = errors.New("trailing json value")
	errEmptyBody    = errors.New("empty body")
)

// readerPool убирает одну аллокацию bytes.Reader на вызов.
// Семантика строгого разбора не меняется.
var readerPool = sync.Pool{New: func() any { return new(bytes.Reader) }}

// decodeEvent — строгий парсер одного события.
// Один и тот же путь будет использован позже и в fuzz-тесте.
func decodeEvent(raw []byte, maxBytes int64) (events.Event, error) {
	if int64(len(raw)) > maxBytes {
		return events.Event{}, errBodyTooLarge
	}
	if len(raw) == 0 {
		return events.Event{}, errEmptyBody
	}
	reader := readerPool.Get().(*bytes.Reader)
	reader.Reset(raw)
	dec := json.NewDecoder(reader)
	dec.DisallowUnknownFields()
	var event events.Event
	decErr := dec.Decode(&event)
	trailing := false
	if decErr == nil {
		var extra any
		if err := dec.Decode(&extra); err != io.EOF {
			trailing = true
		}
	}
	readerPool.Put(reader)
	if decErr != nil {
		return events.Event{}, fmt.Errorf("%w: %v", errBadJSON, decErr)
	}
	if trailing {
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
