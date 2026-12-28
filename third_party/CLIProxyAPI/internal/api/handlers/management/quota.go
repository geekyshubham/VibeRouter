package management

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gin-gonic/gin"
	"golang.org/x/oauth2"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/providerstatus"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/quota"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

// accountConsole holds what the console's account pages need: the limits of the accounts and
// the state of their providers. Both are opened when they are first asked for.
type accountConsole struct {
	limitsOnce sync.Once
	limits     atomic.Pointer[quota.Service]
	statusOnce sync.Once
	status     *providerstatus.Service
	transport  func(*coreauth.Auth) http.RoundTripper // replaced in tests
}

// StartAccountChecks begins checking limits in the background. On a Mac it does not: the app
// already asks the same providers, so the checks run only while the console is open.
func (h *Handler) StartAccountChecks() {
	if runtime.GOOS != "darwin" {
		// The accounts are loaded just after the routes are set up.
		time.AfterFunc(10*time.Second, func() { h.limits() })
	}
}

// StopAccountChecks ends the checks and saves the last readings, if any were made.
func (h *Handler) StopAccountChecks() {
	if service := h.accounts.limits.Load(); service != nil {
		service.Close()
	}
}

func (h *Handler) limits() *quota.Service {
	h.accounts.limitsOnce.Do(func() {
		dir, _ := h.ConsoleData()
		service := quota.New(quota.Options{
			Dir:        dir,
			Accounts:   h.limitAccounts,
			Token:      h.limitToken,
			Renew:      h.limitRenew,
			Transport:  func(id string) http.RoundTripper { return h.accountTransport(h.authByID(id)) },
			Interval:   func() time.Duration { return time.Duration(h.consoleChoices().LimitsRefreshMinutes) * time.Minute },
			Background: runtime.GOOS != "darwin",
			AutoStart:  func(provider string) (bool, time.Duration) { return h.consoleChoices().AutoStart(provider) },
		})
		service.Start()
		h.accounts.limits.Store(service)
	})
	return h.accounts.limits.Load()
}

func (h *Handler) consoleChoices() consoledata.Settings {
	if _, settings := h.ConsoleData(); settings != nil {
		return settings.Get()
	}
	return consoledata.Defaults()
}

// state returns the auth manager and the configuration in use now.
func (h *Handler) state() (*coreauth.Manager, *config.Config) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.authManager, h.cfg
}

func (h *Handler) authByID(id string) *coreauth.Auth {
	manager, _ := h.state()
	if manager == nil {
		return nil
	}
	auth, _ := manager.GetByID(id)
	return auth
}

// accountTransport uses the account's own proxy, else the one for all accounts.
func (h *Handler) accountTransport(auth *coreauth.Auth) http.RoundTripper {
	if h.accounts.transport != nil {
		return h.accounts.transport(auth)
	}
	return h.apiCallTransport(auth)
}

// listed reports whether GET /auth-files shows the account.
func listed(auth *coreauth.Auth) bool {
	if auth == nil {
		return false
	}
	off := auth.Disabled || auth.Status == coreauth.StatusDisabled
	if isRuntimeOnlyAuth(auth) {
		return !off
	}
	path := strings.TrimSpace(authAttribute(auth, "path"))
	if path == "" || strings.HasPrefix(filepath.Base(accountName(auth)), ".") {
		return false
	}
	if off { // a removed account stays in memory for a while
		if _, err := os.Stat(path); os.IsNotExist(err) {
			return false
		}
	}
	return true
}

func accountName(auth *coreauth.Auth) string {
	if name := strings.TrimSpace(auth.FileName); name != "" {
		return name
	}
	return auth.ID
}

// limitAccounts lists the accounts of the console, and the API keys whose provider says how
// much is left.
func (h *Handler) limitAccounts() []quota.Account {
	manager, cfg := h.state()
	if manager == nil {
		return nil
	}
	var out []quota.Account
	for _, auth := range manager.List() {
		provider := strings.ToLower(strings.TrimSpace(auth.Provider))
		apiKey := authAttribute(auth, "api_key") != ""
		reader := quota.ReaderFor(provider, authAttribute(auth, "base_url"), apiKey)
		name := accountName(auth)
		if apiKey {
			if reader == "" || auth.Disabled { // a key that was removed stays in memory
				continue
			}
			name = auth.Label
		} else if !listed(auth) {
			continue
		}
		expires, _ := auth.ExpirationTime()
		out = append(out, quota.Account{
			ID: auth.ID, Index: auth.EnsureIndex(), Name: name, Provider: provider, Reader: reader,
			Identity: accountIdentity(auth), Session: digestOf(accountToken(auth), savedText(auth, "refresh_token", "refreshToken")),
			Off:              auth.Disabled || auth.Status == coreauth.StatusDisabled || (!apiKey && providerOff(cfg, provider)),
			RenewedElsewhere: leftToClaudeCode(auth, runtime.GOOS) || manager.RenewedElsewhere(auth),
			ExpiresAt:        expires,
			Metadata:         auth.Metadata,
		})
	}
	return out
}

// leftToClaudeCode reports whether the Mac app left the renewal of a sign-in to Claude Code. In a
// copy of the file on another computer nobody renews it, and its owner has to sign in there.
func leftToClaudeCode(auth *coreauth.Auth, system string) bool {
	_, parked := auth.Metadata["viberouter_parked_refresh_token"]
	return parked && system == "darwin"
}

// accountToken is the credential in use, whatever kind of file it came from.
func accountToken(auth *coreauth.Auth) string {
	if token := tokenValueForAuth(auth); token != "" {
		return token
	}
	return savedText(auth, "api_key", "apiKey", "key")
}

func savedText(auth *coreauth.Auth, keys ...string) string {
	for _, key := range keys {
		if value := stringValue(auth.Metadata, key); value != "" {
			return value
		}
	}
	return ""
}

// accountIdentity changes when the file holds another person's sign-in. It is saved with the
// limits, so it is a digest and never the credential itself.
func accountIdentity(auth *coreauth.Auth) string {
	who := []string{auth.Provider}
	for _, keys := range [][]string{{"account_id"}, {"user_id", "userId"}, {"sub"}, {"email"}} {
		if value := savedText(auth, keys...); value != "" {
			who = append(who, strings.ToLower(value))
		}
	}
	if len(who) == 1 {
		who = append(who, auth.ID, savedText(auth, "client_id"), authAttribute(auth, "api_key"))
	}
	return digestOf(who...)
}

func digestOf(parts ...string) string {
	sum := sha256.Sum256([]byte(strings.Join(parts, "\x00")))
	return hex.EncodeToString(sum[:8])
}

func (h *Handler) limitToken(ctx context.Context, id string) (string, error) {
	auth := h.authByID(id)
	if auth == nil {
		return "", quota.ErrSignInEnded
	}
	token, err := h.resolveTokenForAuth(ctx, auth)
	if err != nil {
		if signInRefused(err) {
			return "", quota.ErrSignInEnded
		}
		return "", err
	}
	if token == "" {
		token = accountToken(auth)
	}
	return token, nil
}

func (h *Handler) limitRenew(ctx context.Context, id string) error {
	manager, _ := h.state()
	if manager == nil {
		return quota.ErrCannotRenew
	}
	if manager.RenewalsHeld() {
		return errors.New("the server has just started")
	}
	// Stopping must not interrupt a renewal: the old token no longer works once it was sent.
	err := manager.RefreshNow(context.WithoutCancel(ctx), id)
	switch {
	case errors.Is(err, coreauth.ErrCannotRenew):
		return quota.ErrCannotRenew
	case signInRefused(err):
		return quota.ErrSignInEnded
	}
	return err
}

// signInRefused reports whether a failed renewal means that the owner has to sign in again, and
// not that the provider could not be reached.
func signInRefused(err error) bool {
	if err == nil {
		return false
	}
	var status interface{ StatusCode() int }
	if errors.As(err, &status) {
		return slices.Contains([]int{400, 401}, status.StatusCode())
	}
	var retrieve *oauth2.RetrieveError
	if errors.As(err, &retrieve) && retrieve.Response != nil {
		return slices.Contains([]int{400, 401}, retrieve.Response.StatusCode)
	}
	text := strings.ToLower(err.Error())
	for _, sign := range []string{"invalid_grant", "refresh_token_reused", "status 400", "status 401"} {
		if strings.Contains(text, sign) {
			return true
		}
	}
	return false
}

// GetQuota answers from memory with what every account has left.
//
// GET /v0/management/quota
func (h *Handler) GetQuota(c *gin.Context) { c.JSON(http.StatusOK, h.limits().Report()) }

// GetQuotaForecast says how long each provider's accounts last together.
//
// GET /v0/management/quota/forecast
func (h *Handler) GetQuotaForecast(c *gin.Context) { c.JSON(http.StatusOK, h.limits().Forecast()) }

// PostQuotaRefresh starts checking one account, or all of them, and does not wait for it.
//
// POST /v0/management/quota/refresh {"auth_index": "..."}
func (h *Handler) PostQuotaRefresh(c *gin.Context) {
	var body struct {
		AuthIndex string `json:"auth_index"`
	}
	if c.Request.ContentLength != 0 {
		if err := c.ShouldBindJSON(&body); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
			return
		}
	}
	if !h.limits().Refresh(strings.TrimSpace(body.AuthIndex)) {
		c.JSON(http.StatusNotFound, gin.H{"error": accountNotFoundMessage})
		return
	}
	c.JSON(http.StatusAccepted, gin.H{"status": "ok"})
}

// PostQuotaStart sends one very short request, so that the 5-hour limit of an account starts
// counting now.
//
// POST /v0/management/quota/start {"auth_index": "..."}
func (h *Handler) PostQuotaStart(c *gin.Context) { h.quotaAction(c, h.limits().StartLimit) }

// PostQuotaUseReset uses one of the account's saved limit resets, which cannot be undone.
//
// POST /v0/management/quota/use-reset {"auth_index": "..."}
func (h *Handler) PostQuotaUseReset(c *gin.Context) { h.quotaAction(c, h.limits().UseReset) }

func (h *Handler) quotaAction(c *gin.Context, act func(index string) (string, error)) {
	var body struct {
		AuthIndex string `json:"auth_index"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || strings.TrimSpace(body.AuthIndex) == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	message, err := act(strings.TrimSpace(body.AuthIndex))
	switch {
	case errors.Is(err, quota.ErrNoAccount):
		c.JSON(http.StatusNotFound, gin.H{"error": accountNotFoundMessage})
	case err != nil:
		c.JSON(http.StatusConflict, gin.H{"error": err.Error()})
	default:
		c.JSON(http.StatusOK, gin.H{"status": "ok", "message": message})
	}
}

// accountPlan names the plan from the last check, else from the sign-in itself.
func (h *Handler) accountPlan(auth *coreauth.Auth) (quota.Plan, bool) {
	var plan quota.Plan
	if service := h.accounts.limits.Load(); service != nil {
		plan = service.Plan(auth.ID)
	}
	if plan == (quota.Plan{}) && strings.EqualFold(auth.Provider, "codex") {
		if claims := extractCodexIDTokenClaims(auth); claims != nil {
			planType, _ := claims["plan_type"].(string)
			plan = quota.CodexPlan(planType)
		}
	}
	return plan, plan != quota.Plan{}
}
