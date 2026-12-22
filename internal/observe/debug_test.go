package observe_test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"example.org/auguard/internal/observe"
)

func TestValidateDebugAddr(t *testing.T) {
	cases := []struct {
		addr    string
		wantErr bool
	}{
		{"", false},
		{"127.0.0.1:6060", false},
		{"0.0.0.0:6060", true},
		{"127.0.0.1:8080", true},
		{"192.168.1.5:6060", true},
		{"[::]:6060", true},
		{"localhost:6060", true},
	}
	for _, tc := range cases {
		t.Run(tc.addr, func(t *testing.T) {
			err := observe.ValidateDebugAddr(tc.addr)
			if tc.wantErr && err == nil {
				t.Fatal("want error")
			}
			if !tc.wantErr && err != nil {
				t.Fatalf("want nil, got %v", err)
			}
		})
	}
}

func TestDebugHandlerServesPprofIndex(t *testing.T) {
	ts := httptest.NewServer(observe.DebugHandler())
	defer ts.Close()
	resp, err := ts.Client().Get(ts.URL + "/debug/pprof/")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("pprof index=%d", resp.StatusCode)
	}
}

func TestDefaultMuxHasNoPprof(t *testing.T) {
	req := httptest.NewRequest("GET", "/debug/pprof/", nil)
	rec := httptest.NewRecorder()
	http.DefaultServeMux.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("default mux pprof=%d want 404", rec.Code)
	}
}
