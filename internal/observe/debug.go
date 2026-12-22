package observe

import (
	"errors"
	"net"
	"net/http"
	"net/http/pprof"
)

// DebugAddr — единственный разрешённый адрес диагностики.
const DebugAddr = "127.0.0.1:6060"

// Импорт net/http/pprof регистрирует обработчики на DefaultServeMux через init;
// сбрасываем его, чтобы диагностика существовала только на приватном mux.
func init() { http.DefaultServeMux = http.NewServeMux() }

var ErrDebugAddr = errors.New("debug addr must be 127.0.0.1:6060 or empty")

func ValidateDebugAddr(addr string) error {
	if addr == "" {
		return nil
	}
	if addr != DebugAddr {
		return ErrDebugAddr
	}
	host, port, err := net.SplitHostPort(addr)
	if err != nil || host != "127.0.0.1" || port != "6060" {
		return ErrDebugAddr
	}
	return nil
}

// DebugHandler возвращает приватный mux. Обработчики pprof не регистрируются
// ни на http.DefaultServeMux, ни на маршрутизаторе API.
func DebugHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/debug/pprof/", pprof.Index)
	mux.HandleFunc("/debug/pprof/cmdline", pprof.Cmdline)
	mux.HandleFunc("/debug/pprof/profile", pprof.Profile)
	mux.HandleFunc("/debug/pprof/symbol", pprof.Symbol)
	mux.HandleFunc("/debug/pprof/trace", pprof.Trace)
	return mux
}
