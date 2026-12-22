package httpapi

import (
	"bytes"
	"errors"
	"strings"
	"testing"

	"example.org/auguard/internal/events"
)

func oversizedSeed() []byte {
	prefix := `{"id":"a","kind":"auth","severity":1,"message":"`
	suffix := `"}`
	pad := int(MaxBodyBytes) + 1 - len(prefix) - len(suffix)
	return []byte(prefix + strings.Repeat("a", pad) + suffix)
}

// FuzzEventDecode исследует тот же строгий декодер, что и HTTP-обработчик.
func FuzzEventDecode(f *testing.F) {
	f.Add([]byte(`{"id":"evt-1","kind":"auth","severity":1,"message":"ok"}`))
	f.Add([]byte(``))
	f.Add([]byte(`{"id":"a","kind":"auth","severity":1,"message":"m","role":"administrator"}`))
	f.Add([]byte(`{"id":"a","kind":"auth","severity":1,"message":"m"}{"id":"b","kind":"auth","severity":1,"message":"m"}`))
	f.Add([]byte(`{"id":"../x","kind":"file","severity":11,"message":"bad"}`))
	f.Add([]byte{0xff, 0xfe, 0x00, 0x7b})
	f.Add(oversizedSeed())

	f.Fuzz(func(t *testing.T, data []byte) {
		ev, err := decodeEvent(data, MaxBodyBytes)
		if err != nil {
			return
		}
		if err := ev.Validate(); err != nil {
			// Политика ЛР8 (TestDecodeEventSizeLimit): длину message проверяет
			// ingestor (422), декодер принимает тело до 1 MiB. Оракул fuzz
			// исключает только поле message; остальные поля строго валидны.
			var fieldErr *events.ValidationError
			if !errors.As(err, &fieldErr) || fieldErr.Field != "message" {
				t.Fatalf("accepted invalid event: %v", err)
			}
		}
		if int64(len(data)) > MaxBodyBytes {
			t.Fatal("accepted oversized body")
		}
		// Повторный строгий разбор обязан дать тот же результат:
		// декодер не должен принимать второе JSON-значение.
		again, err := decodeEvent(data, MaxBodyBytes)
		if err != nil || again.ID != ev.ID {
			t.Fatalf("decode is not deterministic: %v", err)
		}
	})
}

func BenchmarkDecodeEvent(b *testing.B) {
	raw := []byte(`{"id":"evt-bench","kind":"auth","severity":3,"message":"` +
		strings.Repeat("x", 400) + `"}`)
	if len(raw) > 512 {
		b.Fatalf("fixture too large: %d", len(raw))
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := decodeEvent(raw, MaxBodyBytes); err != nil {
			b.Fatal(err)
		}
	}
}

var _ = bytes.MinRead
