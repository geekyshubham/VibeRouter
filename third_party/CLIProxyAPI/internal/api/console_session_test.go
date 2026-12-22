package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	managementHandlers "github.com/router-for-me/CLIProxyAPI/v7/internal/api/handlers/management"
)

func managementCall(t *testing.T, s *Server, method, path, bearer, body string) (int, map[string]any) {
	t.Helper()
	req := httptest.NewRequest(method, "/v0/management"+path, strings.NewReader(body))
	req.RemoteAddr = "127.0.0.1:50000"
	req.Host = "localhost:8318"
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	rec := httptest.NewRecorder()
	s.engine.ServeHTTP(rec, req)
	out := map[string]any{}
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

func TestConsoleSignsInWithATicket(t *testing.T) {
	t.Setenv("MANAGEMENT_PASSWORD", "test-management-key")
	s := newTestServer(t)

	if code, body := managementCall(t, s, http.MethodPost, "/login-ticket", "", ""); code != http.StatusUnauthorized || body["error"] == nil {
		t.Fatalf("ticket without the key: %d %v", code, body)
	}
	code, body := managementCall(t, s, http.MethodPost, "/login-ticket", "test-management-key", "")
	ticket, _ := body["ticket"].(string)
	if code != http.StatusOK || ticket == "" {
		t.Fatalf("ticket: %d %v", code, body)
	}

	code, body = managementCall(t, s, http.MethodPost, "/session", "", `{"ticket":"`+ticket+`"}`)
	token, _ := body["token"].(string)
	expires, err := time.Parse(time.RFC3339, body["expires_at"].(string))
	if code != http.StatusOK || token == "" || err != nil || time.Until(expires) < 11*time.Hour {
		t.Fatalf("session: %d %v", code, err)
	}
	if code, _ = managementCall(t, s, http.MethodPost, "/session", "", `{"ticket":"`+ticket+`"}`); code != http.StatusUnauthorized {
		t.Fatalf("a used ticket worked again: %d", code)
	}

	if code, body = managementCall(t, s, http.MethodGet, "/client-info", token, ""); code != http.StatusOK || body["client_port_ok"] != true || body["platform"] == "" {
		t.Fatalf("client-info with a session: %d %v", code, body)
	}
	if code, _ = managementCall(t, s, http.MethodPost, "/login-ticket", token, ""); code != http.StatusForbidden {
		t.Fatalf("a session must not mint tickets: %d", code)
	}
	managementCall(t, s, http.MethodDelete, "/session", token, "")
	if code, _ = managementCall(t, s, http.MethodGet, "/client-info", token, ""); code != http.StatusUnauthorized {
		t.Fatalf("signing out left the session working: %d", code)
	}
}

func TestStaleSessionsAndTicketsDoNotLockTheKey(t *testing.T) {
	t.Setenv("MANAGEMENT_PASSWORD", "test-management-key")
	s := newTestServer(t)
	for i := 0; i < 5; i++ {
		if code, _ := managementCall(t, s, http.MethodGet, "/debug", "vrs_stale", ""); code != http.StatusUnauthorized {
			t.Fatalf("stale session %d: %d", i, code)
		}
		if code, _ := managementCall(t, s, http.MethodPost, "/session", "", `{"ticket":"stale"}`); code != http.StatusUnauthorized {
			t.Fatalf("stale ticket %d: %d", i, code)
		}
	}
	if code, _ := managementCall(t, s, http.MethodGet, "/debug", "vrs_stale", ""); code != http.StatusForbidden {
		t.Fatalf("sessions must be rate limited: %d", code)
	}
	if code, _ := managementCall(t, s, http.MethodPost, "/session", "", `{"ticket":"stale"}`); code != http.StatusForbidden {
		t.Fatalf("tickets must be rate limited: %d", code)
	}
	code, body := managementCall(t, s, http.MethodPost, "/login-ticket", "test-management-key", "")
	if code != http.StatusOK {
		t.Fatalf("the key was locked: %d %v", code, body)
	}
	ticket, _ := body["ticket"].(string)
	if code, _ = managementCall(t, s, http.MethodPost, "/session", "", `{"ticket":"`+ticket+`"}`); code != http.StatusOK {
		t.Fatalf("a new ticket was refused: %d", code)
	}
}

func TestOAuthCallbackOutsideASignInIsRefused(t *testing.T) {
	s := newTestServer(t)
	for _, path := range []string{"/anthropic/callback", "/codex/callback", "/google/callback", "/antigravity/callback", "/xai/callback"} {
		rec := httptest.NewRecorder()
		s.engine.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path+"?state=nobody&code=x", nil))
		if rec.Code != http.StatusBadRequest || !strings.Contains(rec.Body.String(), "out of date") {
			t.Errorf("%s: %d", path, rec.Code)
		}
	}
	managementHandlers.RegisterOAuthSession("waiting-state", "xai")
	rec := httptest.NewRecorder()
	s.engine.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/xai/callback?state=waiting-state&code=x", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("waiting sign-in: %d", rec.Code)
	}
}
