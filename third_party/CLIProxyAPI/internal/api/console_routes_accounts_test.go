package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestConsoleAccountRoutesNeedTheKeyAndAnswer(t *testing.T) {
	t.Setenv("MANAGEMENT_PASSWORD", "test-management-key")
	t.Setenv("WRITABLE_PATH", t.TempDir())
	server := newTestServer(t)
	for _, route := range []struct {
		method, path, body string
		want               int
	}{
		{"GET", "/quota", "", 200}, {"POST", "/quota/refresh", `{}`, 202}, {"POST", "/quota/refresh", "", 202}, {"GET", "/quota/forecast", "", 200},
		{"POST", "/quota/start", `{}`, 400}, {"POST", "/quota/start", `{"auth_index":"nobody"}`, 404}, {"POST", "/quota/use-reset", "", 400}, {"POST", "/quota/use-reset", `{"auth_index":"nobody"}`, 404},
		{"GET", "/providers", "", 200}, {"PATCH", "/providers/status", `{"provider":"nobody","disabled":true}`, 404}, {"GET", "/provider-status", "", 200},
		{"POST", "/device-sign-in", `{"provider":"nobody"}`, 400}, {"POST", "/auth-files/refresh", `{"name":"gone.json"}`, 404},
		{"POST", "/openai-compatibility", `{}`, 400}, {"POST", "/openai-compatibility/models", `{}`, 400},
	} {
		for _, key := range []string{"", "test-management-key"} {
			req := httptest.NewRequest(route.method, "/v0/management"+route.path, strings.NewReader(route.body))
			req.RemoteAddr, req.Host = "127.0.0.1:50000", "localhost"
			want := http.StatusUnauthorized
			if key != "" {
				req.Header.Set("Authorization", "Bearer "+key)
				want = route.want
			}
			rec := httptest.NewRecorder()
			server.engine.ServeHTTP(rec, req)
			if rec.Code != want {
				t.Errorf("%s %s with key %q: %d %s, want %d", route.method, route.path, key, rec.Code, rec.Body, want)
			}
		}
	}
}
