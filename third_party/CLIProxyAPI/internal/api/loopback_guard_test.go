package api

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/gin-gonic/gin"
)

func TestLoopbackGuard(t *testing.T) {
	gin.SetMode(gin.TestMode)
	engine := gin.New()
	engine.Use(loopbackGuard(""), corsMiddleware())
	engine.Any("/v0/management/auth-files", func(c *gin.Context) { c.Status(http.StatusOK) })
	engine.Any("/v1/messages", func(c *gin.Context) { c.Status(http.StatusOK) })

	cases := []struct {
		name, method, path, peer, host, origin string
		want                                   int
	}{
		{"native client", "GET", "/v1/messages", "127.0.0.1:5000", "localhost:8318", "", 200},
		{"ipv6 loopback", "GET", "/v1/messages", "[::1]:5000", "[::1]:8318", "", 200},
		{"console", "GET", "/v0/management/auth-files", "127.0.0.1:5000", "127.0.0.1:8318", "http://127.0.0.1:8318", 200},
		{"rebinding without origin", "GET", "/v0/management/auth-files", "127.0.0.1:5000", "evil.example:8318", "", 403},
		{"rebinding same origin", "PUT", "/v0/management/auth-files", "127.0.0.1:5000", "evil.example:8318", "http://evil.example:8318", 403},
		{"website calls model API", "POST", "/v1/messages", "127.0.0.1:5000", "127.0.0.1:8318", "https://evil.example", 403},
		{"website preflight", "OPTIONS", "/v1/messages", "127.0.0.1:5000", "127.0.0.1:8318", "https://evil.example", 403},
		{"sandboxed frame", "POST", "/v1/messages", "127.0.0.1:5000", "127.0.0.1:8318", "null", 403},
		{"loopback lookalike", "GET", "/v1/messages", "127.0.0.1:5000", "127.0.0.1.evil.example", "", 403},
		{"editor webview", "POST", "/v1/messages", "127.0.0.1:5000", "127.0.0.1:8318", "vscode-webview://abc", 200},
		{"remote peer is not judged here", "GET", "/v1/messages", "192.168.1.9:5000", "router.lan:8318", "", 200},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(tc.method, tc.path, nil)
			req.RemoteAddr, req.Host = tc.peer, tc.host
			if tc.origin != "" {
				req.Header.Set("Origin", tc.origin)
			}
			rec := httptest.NewRecorder()
			engine.ServeHTTP(rec, req)
			if rec.Code != tc.want {
				t.Fatalf("status = %d, want %d", rec.Code, tc.want)
			}
		})
	}
}

func TestLoopbackGuardPublicHost(t *testing.T) {
	gin.SetMode(gin.TestMode)
	engine := gin.New()
	engine.Use(loopbackGuard("pi.example.ts.net"))
	engine.GET("/", func(c *gin.Context) { c.Status(http.StatusOK) })
	for _, tc := range []struct {
		host, origin string
		want         int
	}{
		{"pi.example.ts.net", "", http.StatusOK},
		{"pi.example.ts.net", "https://pi.example.ts.net", http.StatusOK},
		{"localhost:8317", "", http.StatusOK},
		{"pi.example.ts.net", "http://pi.example.ts.net", http.StatusForbidden},
		{"pi.example.ts.net", "https://evil.example", http.StatusForbidden},
		{"evil.pi.example.ts.net", "", http.StatusForbidden},
		{"evil.example", "", http.StatusForbidden},
	} {
		request := httptest.NewRequest(http.MethodGet, "/", nil)
		request.RemoteAddr, request.Host = "127.0.0.1:5000", tc.host
		if tc.origin != "" {
			request.Header.Set("Origin", tc.origin)
		}
		response := httptest.NewRecorder()
		engine.ServeHTTP(response, request)
		if response.Code != tc.want {
			t.Errorf("host %q origin %q: got %d, want %d", tc.host, tc.origin, response.Code, tc.want)
		}
	}
}
