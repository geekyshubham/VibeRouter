package management

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

// Console sign-in without typing the management key.
//
// The app holds the key. It asks for a ticket, opens the console with it, and the page
// swaps the ticket for a session token. The key therefore never reaches the browser, and a
// ticket left behind in history is already spent.

const (
	loginTicketTTL    = 60 * time.Second
	consoleSessionTTL = 12 * time.Hour

	// consoleSessionPrefix marks session tokens, so an expired one is not mistaken for a
	// wrong management key and does not count towards locking the key.
	consoleSessionPrefix = "vrs_"

	// consoleSessionContextKey is set on requests authorised by a session token.
	consoleSessionContextKey = "management.console-session"
)

// expiringSecrets keeps random secrets in memory until they expire. Only their hashes are kept.
type expiringSecrets struct {
	mu      sync.Mutex
	entries []expiringSecret
}

type expiringSecret struct {
	hash    [sha256.Size]byte
	expires time.Time
}

// issue creates a secret that is valid for ttl.
func (s *expiringSecrets) issue(prefix string, ttl time.Duration, now time.Time) (string, time.Time, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", time.Time{}, err
	}
	secret := prefix + base64.RawURLEncoding.EncodeToString(raw)
	expires := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.dropExpiredLocked(now)
	s.entries = append(s.entries, expiringSecret{hash: sha256.Sum256([]byte(secret)), expires: expires})
	return secret, expires, nil
}

// check reports whether secret is valid, and forgets it when consume is set.
func (s *expiringSecrets) check(secret string, consume bool, now time.Time) bool {
	hash := sha256.Sum256([]byte(secret))

	s.mu.Lock()
	defer s.mu.Unlock()
	s.dropExpiredLocked(now)
	found := -1
	for i := range s.entries {
		if subtle.ConstantTimeCompare(s.entries[i].hash[:], hash[:]) == 1 {
			found = i
		}
	}
	if found < 0 {
		return false
	}
	if consume {
		s.entries = append(s.entries[:found], s.entries[found+1:]...)
	}
	return true
}

func (s *expiringSecrets) clear() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.entries = nil
}

func (s *expiringSecrets) dropExpiredLocked(now time.Time) {
	kept := s.entries[:0]
	for _, entry := range s.entries {
		if now.Before(entry.expires) {
			kept = append(kept, entry)
		}
	}
	s.entries = kept
}

// PostLoginTicket creates a one-time ticket that signs a console page in.
//
// POST /v0/management/login-ticket → {"ticket": "..."}
func (h *Handler) PostLoginTicket(c *gin.Context) {
	// Only the key may create tickets, or a session could keep renewing itself for ever.
	if c.GetBool(consoleSessionContextKey) {
		c.JSON(http.StatusForbidden, gin.H{"error": "Use the management key to create a sign-in ticket."})
		return
	}
	ticket, _, err := h.loginTickets.issue("", loginTicketTTL, time.Now())
	if err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"error": "Could not create a sign-in ticket. Try again."})
		return
	}
	if key := providedKey(c); key != h.envSecret && key != h.localPassword {
		h.mu.Lock()
		h.ticketKey = key
		h.mu.Unlock()
	}
	// The caller has just proved it holds the key, so stale tickets and sessions it tried
	// earlier must not keep the new ticket from working.
	ip := requestRemoteIP(c)
	h.clearFailures(ticketFailures(ip))
	h.clearFailures(sessionFailures(ip))
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{"ticket": ticket})
}

// PostSession exchanges a ticket for a session token. It takes no key: the ticket is the proof.
//
// POST /v0/management/session {"ticket": "..."} → {"token": "...", "expires_at": "..."}
func (h *Handler) PostSession(c *gin.Context) {
	if !requestIsLoopback(c) && !h.remoteAllowed() {
		c.JSON(http.StatusForbidden, gin.H{"error": remoteDisabledMessage})
		return
	}
	bucket := ticketFailures(requestRemoteIP(c))
	if remaining := h.lockedFor(bucket); remaining > 0 {
		c.JSON(http.StatusForbidden, gin.H{"error": lockedMessage(remaining)})
		return
	}
	var body struct {
		Ticket string `json:"ticket"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || strings.TrimSpace(body.Ticket) == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Send the sign-in ticket."})
		return
	}
	now := time.Now()
	if !h.loginTickets.check(strings.TrimSpace(body.Ticket), true, now) {
		h.recordFailure(bucket)
		c.JSON(http.StatusUnauthorized, gin.H{"error": "This sign-in link has expired. Open the console from VibeRouter again."})
		return
	}
	h.clearFailures(bucket)
	token, expires, err := h.consoleSessions.issue(consoleSessionPrefix, consoleSessionTTL, now)
	if err != nil {
		c.JSON(http.StatusInternalServerError, gin.H{"error": "Could not sign in. Open the console from VibeRouter again."})
		return
	}
	c.Header("Cache-Control", "no-store")
	c.JSON(http.StatusOK, gin.H{"token": token, "expires_at": expires.UTC().Format(time.RFC3339)})
}

// DeleteSession signs out the console page that sends it.
//
// DELETE /v0/management/session
func (h *Handler) DeleteSession(c *gin.Context) {
	h.consoleSessions.check(providedKey(c), true, time.Now())
	c.JSON(http.StatusOK, gin.H{"status": "ok"})
}

// authenticateSession judges a request that carries a session token.
func (h *Handler) authenticateSession(clientIP string, localClient bool, token string) (bool, int, string) {
	if !localClient && !h.remoteAllowed() {
		return false, http.StatusForbidden, remoteDisabledMessage
	}
	if h.consoleSessions.check(token, false, time.Now()) {
		return true, 0, ""
	}
	bucket := sessionFailures(clientIP)
	if remaining := h.lockedFor(bucket); remaining > 0 {
		return false, http.StatusForbidden, lockedMessage(remaining)
	}
	h.recordFailure(bucket)
	return false, http.StatusUnauthorized, "Your console session has ended. Open the console from VibeRouter again."
}

// Tickets and sessions are limited like the key but counted apart from it, so a browser tab
// left open cannot lock the key out.
func ticketFailures(ip string) string  { return "ticket:" + ip }
func sessionFailures(ip string) string { return "session:" + ip }
