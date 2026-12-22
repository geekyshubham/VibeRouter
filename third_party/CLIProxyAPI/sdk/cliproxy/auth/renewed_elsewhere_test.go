package auth

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	internalconfig "github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	cliproxyexecutor "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/executor"
)

// tokenExecutor accepts one token and counts renewals.
type tokenExecutor struct {
	provider string
	accepts  string
	requests atomic.Int32
	renewals atomic.Int32
	refresh  func(ctx context.Context, auth *Auth) (*Auth, error)
}

func (e *tokenExecutor) Identifier() string { return e.provider }

func (e *tokenExecutor) try(auth *Auth) error {
	e.requests.Add(1)
	if authAccessToken(auth) != e.accepts {
		return &Error{Message: "token refused", HTTPStatus: http.StatusUnauthorized}
	}
	return nil
}

func (e *tokenExecutor) Execute(_ context.Context, auth *Auth, _ cliproxyexecutor.Request, _ cliproxyexecutor.Options) (cliproxyexecutor.Response, error) {
	return cliproxyexecutor.Response{Payload: []byte("ok")}, e.try(auth)
}

func (e *tokenExecutor) CountTokens(ctx context.Context, auth *Auth, req cliproxyexecutor.Request, opts cliproxyexecutor.Options) (cliproxyexecutor.Response, error) {
	return e.Execute(ctx, auth, req, opts)
}

func (e *tokenExecutor) ExecuteStream(_ context.Context, auth *Auth, _ cliproxyexecutor.Request, _ cliproxyexecutor.Options) (*cliproxyexecutor.StreamResult, error) {
	if err := e.try(auth); err != nil {
		return nil, err
	}
	chunks := make(chan cliproxyexecutor.StreamChunk, 1)
	chunks <- cliproxyexecutor.StreamChunk{Payload: []byte("ok")}
	close(chunks)
	return &cliproxyexecutor.StreamResult{Chunks: chunks}, nil
}

func (e *tokenExecutor) HttpRequest(context.Context, *Auth, *http.Request) (*http.Response, error) {
	return nil, http.ErrNotSupported
}

func (e *tokenExecutor) Refresh(ctx context.Context, auth *Auth) (*Auth, error) {
	e.renewals.Add(1)
	if e.refresh != nil {
		return e.refresh(ctx, auth)
	}
	return auth, nil
}

func newTokenManager(t *testing.T, provider string, elsewhere bool) (*Manager, *tokenExecutor, func(token string)) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "a.json")
	write := func(token string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(`{"type":"`+provider+`","email":"user@example.com","access_token":"`+token+`","refresh_token":"rt"}`), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("old")
	m := NewManager(nil, nil, nil)
	m.SetConfig(&internalconfig.Config{DisableAuthRefresh: elsewhere})
	executor := &tokenExecutor{provider: provider, accepts: "new"}
	m.RegisterExecutor(executor)
	_, err := m.Register(t.Context(), &Auth{
		ID: "a.json", Provider: provider, Status: StatusActive, Attributes: map[string]string{"path": path},
		Metadata: map[string]any{"type": provider, "email": "user@example.com", "access_token": "old", "refresh_token": "rt", "expired": "2020-01-01T00:00:00Z"},
	})
	if err != nil {
		t.Fatal(err)
	}
	return m, executor, write
}

func TestARefusedTokenIsReadAgainFromTheFile(t *testing.T) {
	calls := map[string]func(*Manager, string) error{
		"execute": func(m *Manager, provider string) error {
			_, err := m.Execute(t.Context(), []string{provider}, cliproxyexecutor.Request{}, cliproxyexecutor.Options{})
			return err
		},
		"count": func(m *Manager, provider string) error {
			_, err := m.ExecuteCount(t.Context(), []string{provider}, cliproxyexecutor.Request{}, cliproxyexecutor.Options{})
			return err
		},
		"stream": func(m *Manager, provider string) error {
			result, err := m.ExecuteStream(t.Context(), []string{provider}, cliproxyexecutor.Request{}, cliproxyexecutor.Options{})
			if err == nil {
				for range result.Chunks {
				}
			}
			return err
		},
	}
	for name, run := range calls {
		m, executor, write := newTokenManager(t, "claude", true)
		write("new")
		if err := run(m, "claude"); err != nil {
			t.Errorf("%s: %v", name, err)
		}
		if got := executor.requests.Load(); got != 2 || executor.renewals.Load() != 0 {
			t.Errorf("%s: %d requests and %d renewals, want 2 and 0", name, got, executor.renewals.Load())
		}
		if auth, _ := m.GetByID("a.json"); authAccessToken(auth) != "new" || !auth.ReadyFor("", time.Now()) {
			t.Errorf("%s: the new token is not in use: %+v", name, auth)
		}

		m, executor, _ = newTokenManager(t, "claude", true)
		if err := run(m, "claude"); err == nil || executor.requests.Load() != 1 {
			t.Errorf("%s: with nothing newer in the file: %v after %d requests, want an error after 1", name, err, executor.requests.Load())
		}
	}
}

func TestDisableAuthRefreshLeavesOnlyRotatingSignInsAlone(t *testing.T) {
	for _, test := range []struct {
		provider  string
		elsewhere bool
		renewals  int32
		token     string
	}{
		{"claude", true, 0, "new"}, {"codex", true, 0, "new"}, {"xai", true, 0, "new"}, {"kimi", true, 0, "new"},
		{"antigravity", true, 1, "old"}, {"claude", false, 1, "old"},
	} {
		m, executor, write := newTokenManager(t, test.provider, test.elsewhere)
		write("new")
		m.refreshAuth(t.Context(), "a.json")
		auth, _ := m.GetByID("a.json")
		if got := executor.renewals.Load(); got != test.renewals || authAccessToken(auth) != test.token {
			t.Errorf("%s (disable-auth-refresh: %v): %d renewals and token %q, want %d and %q",
				test.provider, test.elsewhere, got, authAccessToken(auth), test.renewals, test.token)
		}
	}
}

func TestANewTokenEndsTheWaitAfterARefusal(t *testing.T) {
	m, _, _ := newTokenManager(t, "claude", false)
	m.MarkResult(t.Context(), Result{AuthID: "a.json", Provider: "claude", Model: "m", Error: &Error{Message: "refused", HTTPStatus: http.StatusUnauthorized}})
	auth, _ := m.GetByID("a.json")
	if auth.ReadyFor("m", time.Now()) {
		t.Fatal("a refused account still counts as ready")
	}
	loaded := auth.Clone()
	loaded.ModelStates, loaded.LastError, loaded.Status = nil, nil, StatusActive
	loaded.Metadata["access_token"] = "new"
	if auth, _ = m.Update(WithSkipPersist(t.Context()), loaded); !auth.ReadyFor("m", time.Now()) {
		t.Fatalf("the account still waits with its new token: %+v", auth.ModelStates["m"])
	}
}

func TestStopWaitsForARenewalAndSavesIt(t *testing.T) {
	m, executor, _ := newTokenManager(t, "claude", false)
	started, answer := make(chan struct{}), make(chan struct{})
	executor.refresh = func(ctx context.Context, auth *Auth) (*Auth, error) {
		close(started)
		<-answer
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		auth.Metadata["access_token"] = "new"
		auth.Metadata["expired"] = time.Now().Add(24 * time.Hour).Format(time.RFC3339)
		return auth, nil
	}
	lead := 5 * time.Minute
	setRefreshLeadFactory(t, "claude", func() *time.Duration { return &lead })
	m.StartAutoRefresh(t.Context(), time.Hour)
	<-started
	stopped := make(chan struct{})
	go func() {
		m.StopAutoRefresh()
		close(stopped)
	}()
	select {
	case <-stopped:
		t.Fatal("stopped while a renewal was running")
	case <-time.After(50 * time.Millisecond):
	}
	close(answer)
	<-stopped
	if auth, _ := m.GetByID("a.json"); authAccessToken(auth) != "new" {
		t.Fatalf("the renewed token was lost: %+v", auth.Metadata)
	}
}

func TestARenewalDoesNotUndoWhatHappenedMeanwhile(t *testing.T) {
	m, executor, _ := newTokenManager(t, "claude", false)
	executor.refresh = func(ctx context.Context, auth *Auth) (*Auth, error) {
		paused, _ := m.GetByID("a.json")
		paused.Disabled, paused.Status = true, StatusDisabled
		paused.Metadata["disabled"], paused.Metadata["note"] = true, "work"
		if _, err := m.Update(WithSkipPersist(ctx), paused); err != nil {
			return nil, err
		}
		auth.Metadata["access_token"] = "new"
		return auth, nil
	}
	m.refreshAuth(t.Context(), "a.json")
	auth, _ := m.GetByID("a.json")
	if !auth.Disabled || auth.Status != StatusDisabled || auth.Metadata["note"] != "work" {
		t.Errorf("the renewal undid the pause or the note: %+v", auth)
	}
	if authAccessToken(auth) != "new" {
		t.Errorf("access token = %q, want the renewed one", authAccessToken(auth))
	}
}

func TestAnAccountPausedInTheFileIsNotTriedAgain(t *testing.T) {
	m, executor, _ := newTokenManager(t, "claude", true)
	auth, _ := m.GetByID("a.json")
	if err := os.WriteFile(auth.Attributes["path"], []byte(`{"type":"claude","access_token":"new","disabled":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := m.Execute(t.Context(), []string{"claude"}, cliproxyexecutor.Request{}, cliproxyexecutor.Options{}); err == nil {
		t.Error("a paused account answered")
	}
	if got := executor.requests.Load(); got != 1 {
		t.Errorf("%d requests, want 1", got)
	}
}
