// Package management provides the management API handlers and middleware
// for configuring the server and managing auth files.
package management

import (
	"crypto/subtle"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/buildinfo"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
	sdkAuth "github.com/router-for-me/CLIProxyAPI/v7/sdk/auth"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	log "github.com/sirupsen/logrus"
	"golang.org/x/crypto/bcrypt"
)

type attemptInfo struct {
	count        int
	blockedUntil time.Time
	lastActivity time.Time // track last activity for cleanup
}

// attemptCleanupInterval controls how often stale IP entries are purged
const attemptCleanupInterval = 1 * time.Hour

// attemptMaxIdleTime controls how long an IP can be idle before cleanup
const attemptMaxIdleTime = 2 * time.Hour

// Handler aggregates config reference, persistence path and helpers.
type Handler struct {
	cfg                 *config.Config
	configFilePath      string
	mu                  sync.Mutex
	attemptsMu          sync.Mutex
	failedAttempts      map[string]*attemptInfo // keyed by client IP, see also ticketFailures
	loginTickets        expiringSecrets
	consoleSessions     expiringSecrets
	ticketKey           string // configured key that last created a ticket, see endStaleSessionsLocked
	authManager         *coreauth.Manager
	tokenStore          coreauth.Store
	localPassword       string
	allowRemoteOverride bool
	envSecret           string
	logDir              string
	postAuthHook        coreauth.PostAuthHook
	consoleOnce         sync.Once // see ConsoleData
	consoleDir          string
	consoleSettings     *consoledata.Store
	accounts            accountConsole // limits and provider status, see quota.go
}

// NewHandler creates a new management handler instance.
func NewHandler(cfg *config.Config, configFilePath string, manager *coreauth.Manager) *Handler {
	envSecret, _ := os.LookupEnv("MANAGEMENT_PASSWORD")
	envSecret = strings.TrimSpace(envSecret)

	h := &Handler{
		cfg:                 cfg,
		configFilePath:      configFilePath,
		failedAttempts:      make(map[string]*attemptInfo),
		authManager:         manager,
		tokenStore:          sdkAuth.GetTokenStore(),
		allowRemoteOverride: envSecret != "",
		envSecret:           envSecret,
	}
	h.startAttemptCleanup()
	return h
}

// startAttemptCleanup launches a background goroutine that periodically
// removes stale IP entries from failedAttempts to prevent memory leaks.
func (h *Handler) startAttemptCleanup() {
	go func() {
		ticker := time.NewTicker(attemptCleanupInterval)
		defer ticker.Stop()
		for range ticker.C {
			h.purgeStaleAttempts()
		}
	}()
}

// purgeStaleAttempts removes IP entries that have been idle beyond attemptMaxIdleTime
// and whose ban (if any) has expired.
func (h *Handler) purgeStaleAttempts() {
	now := time.Now()
	h.attemptsMu.Lock()
	defer h.attemptsMu.Unlock()
	for ip, ai := range h.failedAttempts {
		// Skip if still banned
		if !ai.blockedUntil.IsZero() && now.Before(ai.blockedUntil) {
			continue
		}
		// Remove if idle too long
		if now.Sub(ai.lastActivity) > attemptMaxIdleTime {
			delete(h.failedAttempts, ip)
		}
	}
}

// NewHandler creates a new management handler instance.
func NewHandlerWithoutConfigFilePath(cfg *config.Config, manager *coreauth.Manager) *Handler {
	return NewHandler(cfg, "", manager)
}

// SetConfig updates the in-memory config reference when the server hot-reloads.
func (h *Handler) SetConfig(cfg *config.Config) {
	if h == nil {
		return
	}
	h.mu.Lock()
	h.cfg = cfg
	h.endStaleSessionsLocked()
	h.mu.Unlock()
}

// endStaleSessionsLocked signs every console out once the key that let it in no longer works.
// The stored hash alone cannot tell: the same key gets a new hash each time it is saved.
func (h *Handler) endStaleSessionsLocked() {
	if h.ticketKey == "" || h.cfg == nil {
		return
	}
	if bcrypt.CompareHashAndPassword([]byte(h.cfg.RemoteManagement.SecretKey), []byte(h.ticketKey)) == nil {
		return
	}
	h.ticketKey = ""
	h.loginTickets.clear()
	h.consoleSessions.clear()
}

// SetAuthManager updates the auth manager reference used by management endpoints.
func (h *Handler) SetAuthManager(manager *coreauth.Manager) {
	if h == nil {
		return
	}
	h.mu.Lock()
	h.authManager = manager
	h.mu.Unlock()
}

// SetLocalPassword configures the runtime-local password accepted for localhost requests.
func (h *Handler) SetLocalPassword(password string) { h.localPassword = password }

// SetLogDirectory updates the directory where main.log should be looked up.
func (h *Handler) SetLogDirectory(dir string) {
	if dir == "" {
		return
	}
	if !filepath.IsAbs(dir) {
		if abs, err := filepath.Abs(dir); err == nil {
			dir = abs
		}
	}
	h.logDir = dir
}

// SetPostAuthHook registers a hook to be called after auth record creation but before persistence.
func (h *Handler) SetPostAuthHook(hook coreauth.PostAuthHook) {
	h.postAuthHook = hook
}

// Middleware enforces access control for management endpoints.
// All requests (local and remote) require a valid management key or console session.
// Additionally, remote access requires allow-remote-management=true.
func (h *Handler) Middleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Header("X-CPA-VERSION", buildinfo.Version)
		c.Header("X-CPA-COMMIT", buildinfo.Commit)
		c.Header("X-CPA-BUILD-DATE", buildinfo.BuildDate)

		// Peer address only — NOT c.ClientIP(). The engine runs gin's default trusted-proxy
		// config, so ClientIP() would return the caller's own X-Forwarded-For value and let
		// a remote attacker claim to be loopback. See client_ip.go.
		//
		// This is also the right ban key: keyed on a client-supplied header, an attacker
		// could rotate it for unlimited key guesses and poison other callers' entries.
		clientIP := requestRemoteIP(c)
		localClient := requestIsLoopback(c)

		provided := providedKey(c)
		var (
			allowed    bool
			statusCode int
			errMsg     string
		)
		if strings.HasPrefix(provided, consoleSessionPrefix) {
			allowed, statusCode, errMsg = h.authenticateSession(clientIP, localClient, provided)
			c.Set(consoleSessionContextKey, allowed)
		} else {
			allowed, statusCode, errMsg = h.AuthenticateManagementKey(clientIP, localClient, provided)
		}
		if !allowed {
			c.AbortWithStatusJSON(statusCode, gin.H{"error": errMsg})
			return
		}
		c.Next()
	}
}

// providedKey accepts either Authorization: Bearer <key> or X-Management-Key.
func providedKey(c *gin.Context) string {
	if ah := c.GetHeader("Authorization"); ah != "" {
		if scheme, key, ok := strings.Cut(ah, " "); ok && strings.EqualFold(scheme, "bearer") {
			return key
		}
		return ah
	}
	return c.GetHeader("X-Management-Key")
}

const (
	maxFailedAttempts = 5
	lockDuration      = 30 * time.Minute

	remoteDisabledMessage = "The console is only available on this computer."
	lockedMessagePrefix   = "Too many failed sign-ins."
)

func lockedMessage(remaining time.Duration) string {
	minutes := int((remaining + time.Minute - 1) / time.Minute)
	if minutes <= 1 {
		return lockedMessagePrefix + " Try again in a minute."
	}
	return fmt.Sprintf("%s Try again in %d minutes.", lockedMessagePrefix, minutes)
}

// IsLockedMessage reports whether an AuthenticateManagementKey message means the caller is locked out.
func IsLockedMessage(message string) bool { return strings.HasPrefix(message, lockedMessagePrefix) }

// lockedFor returns how long the bucket stays locked, or zero.
func (h *Handler) lockedFor(bucket string) time.Duration {
	h.attemptsMu.Lock()
	defer h.attemptsMu.Unlock()
	ai := h.failedAttempts[bucket]
	if ai == nil || ai.blockedUntil.IsZero() {
		return 0
	}
	if remaining := time.Until(ai.blockedUntil); remaining > 0 {
		return remaining
	}
	ai.blockedUntil = time.Time{}
	ai.count = 0
	return 0
}

func (h *Handler) recordFailure(bucket string) {
	h.attemptsMu.Lock()
	defer h.attemptsMu.Unlock()
	ai := h.failedAttempts[bucket]
	if ai == nil {
		ai = &attemptInfo{}
		h.failedAttempts[bucket] = ai
	}
	ai.count++
	ai.lastActivity = time.Now()
	if ai.count >= maxFailedAttempts {
		ai.blockedUntil = time.Now().Add(lockDuration)
		ai.count = 0
	}
}

func (h *Handler) clearFailures(bucket string) {
	h.attemptsMu.Lock()
	defer h.attemptsMu.Unlock()
	delete(h.failedAttempts, bucket)
}

func (h *Handler) remoteAllowed() bool {
	return h.allowRemoteOverride || (h.cfg != nil && h.cfg.RemoteManagement.AllowRemote)
}

// AuthenticateManagementKey verifies the provided management key for the given client.
// It mirrors the behaviour of Middleware() so non-HTTP callers can reuse the same logic.
func (h *Handler) AuthenticateManagementKey(clientIP string, localClient bool, provided string) (bool, int, string) {
	if h == nil {
		return false, http.StatusForbidden, remoteDisabledMessage
	}
	if remaining := h.lockedFor(clientIP); remaining > 0 {
		return false, http.StatusForbidden, lockedMessage(remaining)
	}
	if !localClient && !h.remoteAllowed() {
		return false, http.StatusForbidden, remoteDisabledMessage
	}

	secretHash := ""
	if h.cfg != nil {
		secretHash = h.cfg.RemoteManagement.SecretKey
	}
	if secretHash == "" && h.envSecret == "" && h.localPassword == "" {
		return false, http.StatusForbidden, "No management key is set. Open the console from VibeRouter."
	}

	// Sending no key is not a guess. Counting it would let an old browser tab lock the key.
	if provided == "" {
		return false, http.StatusUnauthorized, "Enter the management key."
	}

	valid := (localClient && h.localPassword != "" && subtle.ConstantTimeCompare([]byte(provided), []byte(h.localPassword)) == 1) ||
		(h.envSecret != "" && subtle.ConstantTimeCompare([]byte(provided), []byte(h.envSecret)) == 1) ||
		(secretHash != "" && bcrypt.CompareHashAndPassword([]byte(secretHash), []byte(provided)) == nil)
	if !valid {
		h.recordFailure(clientIP)
		return false, http.StatusUnauthorized, "That management key is not correct."
	}
	h.clearFailures(clientIP)
	return true, 0, ""
}

// persist saves the current in-memory config to disk.
func (h *Handler) persist(c *gin.Context) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.persistLocked(c)
}

// persistLocked saves the current in-memory config to disk.
// It expects the caller to hold h.mu.
func (h *Handler) persistLocked(c *gin.Context) bool {
	// Preserve comments when writing
	if err := config.SaveConfigPreserveComments(h.configFilePath, h.cfg); err != nil {
		log.WithError(err).Error("failed to save config")
		c.JSON(http.StatusInternalServerError, gin.H{"error": saveFailedMessage})
		return false
	}
	c.JSON(http.StatusOK, gin.H{"status": "ok"})
	return true
}

// Helper methods for simple types
func (h *Handler) updateBoolField(c *gin.Context, set func(bool)) {
	var body struct {
		Value *bool `json:"value"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || body.Value == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	set(*body.Value)
	h.persist(c)
}

func (h *Handler) updateIntField(c *gin.Context, set func(int)) {
	var body struct {
		Value *int `json:"value"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || body.Value == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	set(*body.Value)
	h.persist(c)
}

func (h *Handler) updateStringField(c *gin.Context, set func(string)) {
	var body struct {
		Value *string `json:"value"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || body.Value == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	set(*body.Value)
	h.persist(c)
}
