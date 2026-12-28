package management

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	sdkAuth "github.com/router-for-me/CLIProxyAPI/v7/sdk/auth"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

func signInStatus(t *testing.T, h *Handler, state string) string {
	t.Helper()
	var body struct{ Status string }
	if err := json.Unmarshal(call(t, h.GetAuthStatus, http.MethodGet, "?state="+state, "").Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	return body.Status
}

func testRecord() *coreauth.Auth {
	return &coreauth.Auth{ID: "xai-user@example.com.json", Provider: "xai", FileName: "xai-user@example.com.json",
		Metadata: map[string]any{"type": "xai", "email": "user@example.com", "access_token": "synthetic"}}
}

func TestSignInReportsUnknownWaitAndOK(t *testing.T) {
	h := &Handler{cfg: &config.Config{AuthDir: t.TempDir()}, tokenStore: sdkAuth.NewFileTokenStore()}
	if got := signInStatus(t, h, "flow-missing"); got != "unknown" {
		t.Fatalf("missing session: %s", got)
	}
	if got := signInStatus(t, h, ""); got != "unknown" {
		t.Fatalf("no session: %s", got)
	}
	ctx := beginOAuthSession(context.Background(), "flow-ok", "xai")
	if got := signInStatus(t, h, "flow-ok"); got != "wait" {
		t.Fatalf("waiting session: %s", got)
	}
	if _, err := WriteOAuthCallbackFileForPendingSession(h.cfg.AuthDir, "xai", "flow-ok", "the-code", ""); err != nil {
		t.Fatal(err)
	}
	if code, ok := h.waitForCallback(ctx, "flow-ok", "xai"); !ok || code != "the-code" {
		t.Fatalf("callback = %q %v", code, ok)
	}
	h.finishSignIn(ctx, "flow-ok", "xai", testRecord())
	if got := signInStatus(t, h, "flow-ok"); got != "ok" {
		t.Fatalf("finished session: %s", got)
	}
	if _, err := os.Stat(filepath.Join(h.cfg.AuthDir, "xai-user@example.com.json")); err != nil {
		t.Fatal(err)
	}
}

func TestCancelledSignInSavesNothing(t *testing.T) {
	h := &Handler{cfg: &config.Config{AuthDir: t.TempDir()}, tokenStore: sdkAuth.NewFileTokenStore()}
	ctx := beginOAuthSession(context.Background(), "flow-cancel", "xai")
	if rec := call(t, h.DeleteOAuthSession, http.MethodDelete, "?state=flow-cancel", ""); rec.Code != http.StatusOK {
		t.Fatalf("cancel: %d", rec.Code)
	}
	if ctx.Err() == nil {
		t.Fatal("cancelling did not stop the sign-in")
	}
	if _, ok := h.waitForCallback(ctx, "flow-cancel", "xai"); ok {
		t.Fatal("a cancelled sign-in went on")
	}
	h.finishSignIn(ctx, "flow-cancel", "xai", testRecord())
	if entries, _ := os.ReadDir(h.cfg.AuthDir); len(entries) != 0 {
		t.Fatalf("a cancelled sign-in saved %d files", len(entries))
	}
	if got := signInStatus(t, h, "flow-cancel"); got != "unknown" {
		t.Fatalf("cancelled session: %s", got)
	}
	if rec := call(t, h.DeleteOAuthSession, http.MethodDelete, "?state=flow-cancel", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("cancel twice: %d", rec.Code)
	}
}

func TestBusySignInPortEndsTheSession(t *testing.T) {
	busy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = busy.Close() }()
	port := busy.Addr().(*net.TCPAddr).Port
	h := &Handler{cfg: &config.Config{Port: 9999, AuthDir: t.TempDir()}}
	beginOAuthSession(context.Background(), "flow-busy", "xai")
	rec := call(t, func(c *gin.Context) { h.forwardCallback(c, "flow-busy", "xai", port, "/xai/callback") }, http.MethodGet, "?is_webui=true", "")
	if rec.Code != http.StatusConflict || signInStatus(t, h, "flow-busy") != "unknown" {
		t.Fatalf("busy port: %d", rec.Code)
	}
}

func TestCallbackForwarderListensOnLoopbackOnly(t *testing.T) {
	free, _ := net.Listen("tcp", "127.0.0.1:0")
	port := free.Addr().(*net.TCPAddr).Port
	_ = free.Close()
	forwarder, err := startCallbackForwarder(port, "xai", "http://127.0.0.1:1/xai/callback")
	if err != nil {
		t.Fatal(err)
	}
	defer stopCallbackForwarderInstance(port, forwarder)
	addrs, _ := net.InterfaceAddrs()
	for _, addr := range addrs {
		ip, ok := addr.(*net.IPNet)
		if !ok || ip.IP.IsLoopback() || ip.IP.To4() == nil {
			continue
		}
		if conn, errDial := net.DialTimeout("tcp", net.JoinHostPort(ip.IP.String(), strconv.Itoa(port)), 300*time.Millisecond); errDial == nil {
			_ = conn.Close()
			t.Fatalf("the sign-in port answers on %s", ip.IP)
		}
	}
}

func TestPostOAuthCallbackErrorsArePlain(t *testing.T) {
	h := &Handler{cfg: &config.Config{AuthDir: t.TempDir()}}
	beginOAuthSession(context.Background(), "flow-post", "xai")
	for body, want := range map[string]int{
		`{`:                             http.StatusBadRequest,
		`{"provider":"nobody"}`:         http.StatusBadRequest,
		`{"provider":"xai","code":"x"}`: http.StatusBadRequest,
		`{"provider":"xai","code":"x","state":"gone"}`:                                           http.StatusNotFound,
		`{"provider":"codex","code":"x","state":"flow-post"}`:                                    http.StatusBadRequest,
		`{"provider":"xai","redirect_url":"http://127.0.0.1:1/callback?state=flow-post&code=x"}`: http.StatusOK,
	} {
		rec := call(t, h.PostOAuthCallback, http.MethodPost, "", body)
		if rec.Code != want {
			t.Errorf("%s: %d, want %d", body, rec.Code, want)
		}
	}
}
