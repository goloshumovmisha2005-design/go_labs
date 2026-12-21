package pipeline

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"example.org/auguard/internal/events"
)

var (
	ErrTrailingJSON = errors.New("trailing json value")
	ErrLineTooLong  = errors.New("line too long")
	ErrEmptyLine    = errors.New("empty line")
	ErrMaxEvents    = errors.New("max events exceeded")
)

type JSONLSource struct {
	reader       *bufio.Reader
	maxLineBytes int
	maxEvents    int
	count        int
	line         int
}

func NewJSONLSource(r io.Reader, maxLineBytes, maxEvents int) *JSONLSource {
	return &JSONLSource{
		reader:       bufio.NewReader(r),
		maxLineBytes: maxLineBytes,
		maxEvents:    maxEvents,
	}
}

func (s *JSONLSource) Next(ctx context.Context) (events.Event, error) {
	if err := ctx.Err(); err != nil {
		return events.Event{}, err
	}
	if s.count >= s.maxEvents {
		return events.Event{}, ErrMaxEvents
	}
	line, err := s.readLine()
	if err != nil {
		return events.Event{}, err
	}
	s.line++
	if len(line) == 0 {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, ErrEmptyLine)
	}
	dec := json.NewDecoder(bytes.NewReader(line))
	dec.DisallowUnknownFields()
	var event events.Event
	if err := dec.Decode(&event); err != nil {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return events.Event{}, fmt.Errorf("line %d: %w", s.line, ErrTrailingJSON)
	}
	if err := event.Validate(); err != nil {
		return events.Event{}, fmt.Errorf("line %d: %w: %w", s.line, ErrRejected, err)
	}
	s.count++
	return event, nil
}

func (s *JSONLSource) readLine() ([]byte, error) {
	var buf []byte
	for {
		b, err := s.reader.ReadByte()
		if err == io.EOF {
			if len(buf) == 0 {
				return nil, io.EOF
			}
			return buf, nil
		}
		if err != nil {
			return nil, err
		}
		if b == '\n' {
			if len(buf) > 0 && buf[len(buf)-1] == '\r' {
				buf = buf[:len(buf)-1]
			}
			return buf, nil
		}
		buf = append(buf, b)
		if len(buf) > s.maxLineBytes {
			return nil, ErrLineTooLong
		}
	}
}

var _ EventSource = (*JSONLSource)(nil)
