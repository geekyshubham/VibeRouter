package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestConsolePageHeaders(t *testing.T) {
	t.Setenv("VIBEROUTER_CLIENT_PORT", "9123")
	s := newTestServer(t)
	rec := httptest.NewRecorder()
	s.engine.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/management.html", nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "<html") {
		t.Fatalf("console page: %d", rec.Code)
	}
	csp := rec.Header().Get("Content-Security-Policy")
	for _, want := range []string{"frame-ancestors 'none'", "default-src 'none'", "script-src 'sha256-", "connect-src 'self' http://localhost:9123 http://127.0.0.1:9123;"} {
		if !strings.Contains(csp, want) {
			t.Errorf("CSP lacks %q: %s", want, csp)
		}
	}
	if got := strings.Count(csp, "'sha256-"); got != len(inlineScript.FindAllString(rec.Body.String(), -1)) {
		t.Errorf("%d script hashes", got)
	}
	if strings.Contains(strings.Split(csp, "style-src")[0], "unsafe") {
		t.Errorf("scripts are not restricted: %s", csp)
	}
	if rec.Header().Get("X-Content-Type-Options") != "nosniff" || rec.Header().Get("Referrer-Policy") != "no-referrer" {
		t.Errorf("headers = %v", rec.Header())
	}
}
