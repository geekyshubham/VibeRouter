package auth

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"time"

	internalconfig "github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	log "github.com/sirupsen/logrus"
)

// renewedElsewhere reports whether another program renews this sign-in (disable-auth-refresh).
func (m *Manager) renewedElsewhere(auth *Auth) bool {
	cfg, _ := m.runtimeConfig.Load().(*internalconfig.Config)
	if cfg == nil || !cfg.DisableAuthRefresh || auth == nil {
		return false
	}
	switch strings.ToLower(auth.Provider) {
	case "claude", "codex", "xai", "kimi":
		kind, _ := auth.AccountInfo()
		return kind != "api_key"
	}
	return false
}

// withRenewedAuth runs a request. When the provider refuses a token that another program
// renews, the auth file may already hold a newer one, so it is read and tried once.
func withRenewedAuth[T any](ctx context.Context, m *Manager, auth **Auth, run func(*Auth) (T, error)) (T, error) {
	out, err := run(*auth)
	if statusCodeFromError(err) != http.StatusUnauthorized || !m.renewedElsewhere(*auth) {
		return out, err
	}
	renewed := m.reloadAuth(ctx, *auth)
	if renewed == nil {
		return out, err
	}
	*auth = renewed
	return run(renewed)
}

// reloadAuth reads the auth file and returns the account when it holds another token than
// used does. It returns nil when there is nothing newer to try.
func (m *Manager) reloadAuth(ctx context.Context, used *Auth) *Auth {
	current, ok := m.GetByID(used.ID)
	if !ok {
		return nil
	}
	path := current.Attributes["path"]
	if path == "" {
		return nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		log.WithError(err).Warnf("failed to read the sign-in of %s again", used.ID)
		return nil
	}
	metadata := map[string]any{}
	if err = json.Unmarshal(data, &metadata); err != nil {
		log.WithError(err).Warnf("failed to read the sign-in of %s again", used.ID)
		return nil
	}
	provider, _ := metadata["type"].(string)
	token := accessTokenOf(metadata)
	if !strings.EqualFold(provider, current.Provider) || token == "" || token == authAccessToken(used) {
		return nil
	}
	if token == authAccessToken(current) {
		return current // loaded since this request started
	}

	now := time.Now()
	current.Metadata = metadata
	current.LastRefreshedAt = now
	current.NextRefreshAfter = time.Time{}
	current.UpdatedAt = now
	updated, _ := m.Update(WithSkipPersist(ctx), current) // nothing is saved, so nothing can fail
	return updated
}

func authAccessToken(auth *Auth) string {
	if auth == nil {
		return ""
	}
	return accessTokenOf(auth.Metadata)
}

func accessTokenOf(metadata map[string]any) string {
	token, _ := metadata["access_token"].(string)
	return strings.TrimSpace(token)
}

// forgetRefusedToken clears failures that were about the previous token and returns the
// models that can be used again.
func forgetRefusedToken(auth *Auth, now time.Time) []string {
	var models []string
	for model, state := range auth.ModelStates {
		if state != nil && state.LastError != nil && state.LastError.StatusCode() == http.StatusUnauthorized {
			resetModelState(state, now)
			models = append(models, model)
		}
	}
	if hasUnauthorizedAuthFailure(auth) {
		auth.LastError = nil
		auth.StatusMessage = ""
		auth.Unavailable = false
		if auth.Status == StatusError {
			auth.Status = StatusActive
		}
	}
	if len(models) > 0 {
		updateAggregatedAvailability(auth, now)
	}
	return models
}
