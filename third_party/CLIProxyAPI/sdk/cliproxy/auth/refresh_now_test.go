package auth

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"

	internalconfig "github.com/router-for-me/CLIProxyAPI/v7/internal/config"
)

// onceExecutor refuses a refresh token it has seen before, as the providers do.
type onceExecutor struct {
	schedulerTestExecutor
	calls atomic.Int32
	fail  error
	seen  sync.Map
}

func (e *onceExecutor) Identifier() string { return "codex" }

func (e *onceExecutor) Refresh(_ context.Context, auth *Auth) (*Auth, error) {
	n := e.calls.Add(1)
	if e.fail != nil {
		return nil, e.fail
	}
	token, _ := auth.Metadata["refresh_token"].(string)
	if _, used := e.seen.LoadOrStore(token, true); used {
		return nil, errors.New("refresh_token_reused")
	}
	auth.Metadata["access_token"] = "access-" + string(rune('a'+n))
	auth.Metadata["refresh_token"] = "refresh-" + string(rune('a'+n))
	return auth, nil
}

func refreshNowManager(t *testing.T, metadata map[string]any) (*Manager, *onceExecutor) {
	t.Helper()
	m, e := NewManager(nil, nil, nil), &onceExecutor{}
	m.RegisterExecutor(e)
	if _, err := m.Register(t.Context(), &Auth{ID: "a.json", Provider: "codex", Status: StatusActive, Metadata: metadata}); err != nil {
		t.Fatal(err)
	}
	return m, e
}

func TestRefreshNowSpendsARefreshTokenOnce(t *testing.T) {
	m, _ := refreshNowManager(t, map[string]any{"access_token": "old", "refresh_token": "r1"})
	var all sync.WaitGroup
	start := make(chan struct{})
	for i := range 8 {
		all.Go(func() {
			<-start
			if i%2 == 0 {
				m.refreshAuth(t.Context(), "a.json")
			} else if err := m.RefreshNow(t.Context(), "a.json"); err != nil {
				t.Errorf("RefreshNow: %v", err)
			}
		})
	}
	close(start)
	all.Wait()
	auth, _ := m.GetByID("a.json")
	if auth.LastError != nil || authAccessToken(auth) == "old" || auth.LastRefreshedAt.IsZero() {
		t.Fatalf("%+v", auth)
	}
}

func TestRefreshNowReportsFailures(t *testing.T) {
	m, e := refreshNowManager(t, map[string]any{"access_token": "old", "refresh_token": "r1"})
	e.fail = errors.New("offline")
	if err := m.RefreshNow(t.Context(), "a.json"); !errors.Is(err, e.fail) {
		t.Fatalf("err = %v", err)
	}
	if auth, _ := m.GetByID("a.json"); authAccessToken(auth) != "old" || auth.LastError == nil {
		t.Fatalf("%+v", auth)
	}
	if err := m.RefreshNow(t.Context(), "gone.json"); !errors.Is(err, ErrCannotRenew) {
		t.Fatalf("err = %v", err)
	}
	without, _ := refreshNowManager(t, map[string]any{"access_token": "old"})
	if err := without.RefreshNow(t.Context(), "a.json"); !errors.Is(err, ErrCannotRenew) {
		t.Fatalf("without a refresh token: %v", err)
	}
	m.SetConfig(&internalconfig.Config{DisableAuthRefresh: true})
	before := e.calls.Load()
	if err := m.RefreshNow(t.Context(), "a.json"); !errors.Is(err, ErrCannotRenew) || e.calls.Load() != before {
		t.Fatalf("a sign-in that another program renews: %v", err)
	}
	if auth, _ := m.GetByID("a.json"); m.CanRefresh(auth) || !m.RenewedElsewhere(auth) {
		t.Fatal("CanRefresh must be false when another program renews the sign-in")
	}
}
