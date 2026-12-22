package management

import (
	"net/http"
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
)

func newKeyedHandler() *Handler {
	return &Handler{
		cfg:            &config.Config{},
		failedAttempts: make(map[string]*attemptInfo),
		envSecret:      "test-secret",
	}
}

func TestAuthenticateManagementKey_LocalhostIPBan_BlocksCorrectKeyDuringBan(t *testing.T) {
	h := newKeyedHandler()
	for i := 0; i < 5; i++ {
		allowed, statusCode, _ := h.AuthenticateManagementKey("127.0.0.1", true, "wrong-secret")
		if allowed || statusCode != http.StatusUnauthorized {
			t.Fatalf("attempt %d: allowed=%v status=%d", i+1, allowed, statusCode)
		}
	}
	allowed, statusCode, errMsg := h.AuthenticateManagementKey("127.0.0.1", true, "test-secret")
	if allowed || statusCode != http.StatusForbidden || !IsLockedMessage(errMsg) {
		t.Fatalf("while locked: allowed=%v status=%d msg=%q", allowed, statusCode, errMsg)
	}
}

func TestAuthenticateManagementKey_LocalCallersNeedTheKey(t *testing.T) {
	h := newKeyedHandler()
	for i := 0; i < 20; i++ {
		if allowed, status, _ := h.AuthenticateManagementKey("127.0.0.1", true, ""); allowed || status != http.StatusUnauthorized {
			t.Fatalf("no key: allowed=%v status=%d", allowed, status)
		}
	}
	// Requests without a key are not guesses, so they must not lock the real key out.
	if allowed, _, msg := h.AuthenticateManagementKey("127.0.0.1", true, "test-secret"); !allowed {
		t.Fatalf("correct key refused: %s", msg)
	}
	if allowed, status, _ := h.AuthenticateManagementKey("203.0.113.7", false, "test-secret"); allowed || status != http.StatusForbidden {
		t.Fatalf("remote caller: allowed=%v status=%d", allowed, status)
	}
	if allowed, _, _ := (&Handler{failedAttempts: map[string]*attemptInfo{}}).AuthenticateManagementKey("127.0.0.1", true, ""); allowed {
		t.Fatal("a handler without a key must refuse everyone")
	}
}
