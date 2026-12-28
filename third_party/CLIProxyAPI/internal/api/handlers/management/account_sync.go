package management

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	log "github.com/sirupsen/logrus"
)

const (
	syncKeyOnlyMessage = "Connect with the console key to sync accounts."
	syncChangedMessage = "The account changed in the meantime. Read it again."
	maxSyncedAccount   = 1 << 20
)

// syncedAccount is one sign-in file. Digest names the version of its contents.
type syncedAccount struct {
	Name    string          `json:"name"`
	Digest  string          `json:"digest"`
	Content json.RawMessage `json:"content"`
}

// syncAllowed keeps sign-ins away from web pages: they only ever hold a session, and a browser
// names the page that sends a request.
func syncAllowed(c *gin.Context) bool {
	c.Header("Cache-Control", "no-store")
	if c.GetBool(consoleSessionContextKey) || c.GetHeader("Origin") != "" || c.GetHeader("Sec-Fetch-Site") != "" {
		c.JSON(http.StatusForbidden, gin.H{"error": syncKeyOnlyMessage})
		return false
	}
	return true
}

// GetSyncAccounts returns every sign-in with its contents, for the Mac app that shares them.
//
// GET /v0/management/sync/accounts → {"accounts": [{"name", "digest", "content"}]}
func (h *Handler) GetSyncAccounts(c *gin.Context) {
	if !syncAllowed(c) {
		return
	}
	entries, err := os.ReadDir(h.cfg.AuthDir)
	if err != nil {
		log.WithError(err).Error("failed to read the accounts folder")
		c.JSON(http.StatusInternalServerError, gin.H{"error": accountsUnreadableMessage})
		return
	}
	accounts := []syncedAccount{}
	for _, entry := range entries {
		if entry.IsDir() || !syncedName(entry.Name()) {
			continue
		}
		account, errRead := h.readSynced(entry.Name())
		if errors.Is(errRead, os.ErrNotExist) {
			continue
		}
		if errRead != nil { // a missing account would look like a removed one
			log.WithError(errRead).Errorf("failed to read the account %s", entry.Name())
			c.JSON(http.StatusInternalServerError, gin.H{"error": accountsUnreadableMessage})
			return
		}
		accounts = append(accounts, account)
	}
	c.JSON(http.StatusOK, gin.H{"accounts": accounts, "provider_keys": h.syncedProviderKeys()})
}

// syncedKey names an API key of a provider without showing it.
type syncedKey struct {
	Provider string `json:"provider"`
	Digest   string `json:"digest"`
}

func keyDigest(key string) string {
	sum := sha256.Sum256([]byte(strings.TrimSpace(key)))
	return hex.EncodeToString(sum[:])
}

func (h *Handler) syncedProviderKeys() []syncedKey {
	h.mu.Lock()
	defer h.mu.Unlock()
	keys := []syncedKey{}
	for _, provider := range h.cfg.OpenAICompatibility {
		for _, entry := range provider.APIKeyEntries {
			keys = append(keys, syncedKey{Provider: provider.Name, Digest: keyDigest(entry.APIKey)})
		}
	}
	return keys
}

// PostSyncProviderKey adds an API key to a provider, and the provider when it is not there yet.
// A provider that exists keeps its own address, models and other keys.
//
// POST /v0/management/sync/provider-keys {"name", "base-url", "api-key", "models", "headers"}
func (h *Handler) PostSyncProviderKey(c *gin.Context) {
	if !syncAllowed(c) {
		return
	}
	var body compatibleRequest
	if err := c.ShouldBindBodyWithJSON(&body); err != nil || strings.TrimSpace(body.APIKey) == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	if h.addProviderKey(c, body) {
		return
	}
	// The body was kept above, so this reads the same one.
	data, _ := c.Get(gin.BodyBytesKey)
	c.Request.Body = io.NopCloser(bytes.NewReader(data.([]byte)))
	h.PostOpenAICompat(c)
}

// addProviderKey reports whether the provider exists, and has answered the request then.
func (h *Handler) addProviderKey(c *gin.Context, body compatibleRequest) bool {
	name, key := strings.TrimSpace(body.Name), strings.TrimSpace(body.APIKey)
	h.mu.Lock()
	defer h.mu.Unlock()
	providers := slices.Clone(h.cfg.OpenAICompatibility)
	i := slices.IndexFunc(providers, func(p config.OpenAICompatibility) bool { return strings.EqualFold(p.Name, name) })
	if i < 0 {
		return false
	}
	// A key must only ever go to the address it was saved for.
	sent, err := validBaseURL(body.BaseURL)
	if err != nil || !strings.EqualFold(sent, strings.TrimRight(strings.TrimSpace(providers[i].BaseURL), "/")) {
		c.JSON(http.StatusConflict, gin.H{"error": "The key for " + providers[i].Name + " was not added, because the server has another address for it."})
		return true
	}
	if slices.ContainsFunc(providers[i].APIKeyEntries, func(e config.OpenAICompatibilityAPIKey) bool { return e.APIKey == key }) {
		c.JSON(http.StatusOK, gin.H{"status": "ok"})
		return true
	}
	providers[i].APIKeyEntries = append(slices.Clone(providers[i].APIKeyEntries), config.OpenAICompatibilityAPIKey{APIKey: key})
	h.saveOpenAICompat(c, providers)
	return true
}

// DeleteSyncProviderKey removes one API key and keeps the provider.
//
// DELETE /v0/management/sync/provider-keys {"provider", "digest"}
func (h *Handler) DeleteSyncProviderKey(c *gin.Context) {
	if !syncAllowed(c) {
		return
	}
	var body syncedKey
	if err := c.ShouldBindJSON(&body); err != nil || body.Provider == "" || body.Digest == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	providers := slices.Clone(h.cfg.OpenAICompatibility)
	for i := range providers {
		if strings.EqualFold(providers[i].Name, body.Provider) {
			providers[i].APIKeyEntries = slices.DeleteFunc(slices.Clone(providers[i].APIKeyEntries), func(e config.OpenAICompatibilityAPIKey) bool {
				return keyDigest(e.APIKey) == body.Digest
			})
		}
	}
	h.saveOpenAICompat(c, providers)
}

// PutSyncAccount saves one sign-in when it still is the version the caller read. An empty
// "seen" adds a new one.
//
// PUT /v0/management/sync/accounts {"name", "seen", "content"} → {"digest"}
func (h *Handler) PutSyncAccount(c *gin.Context) {
	if !syncAllowed(c) {
		return
	}
	if h.authManager == nil {
		c.JSON(http.StatusServiceUnavailable, gin.H{"error": notReadyMessage})
		return
	}
	var body struct {
		Name    string          `json:"name"`
		Seen    string          `json:"seen"`
		Content json.RawMessage `json:"content"`
	}
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, maxSyncedAccount)
	if err := c.ShouldBindJSON(&body); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	if !syncedName(body.Name) || isUnsafeAuthFileName(body.Name) {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Use a plain file name without folders."})
		return
	}
	var account map[string]any
	if err := json.Unmarshal(body.Content, &account); err != nil || strings.TrimSpace(textField(account, "type")) == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}

	// A renewal that is under way would otherwise be lost, and with it the only valid token.
	path := filepath.Join(h.cfg.AuthDir, body.Name)
	h.authManager.WithoutRenewal(h.authIDForPath(path), func() {
		seen := ""
		current, err := h.readSynced(body.Name)
		if err == nil {
			seen = current.Digest
		} else if !errors.Is(err, os.ErrNotExist) {
			log.WithError(err).Errorf("failed to read the account %s", body.Name)
			c.JSON(http.StatusInternalServerError, gin.H{"error": accountsUnreadableMessage})
			return
		}
		if seen != body.Seen {
			c.JSON(http.StatusConflict, gin.H{"error": syncChangedMessage})
			return
		}
		if err = h.writeAuthFile(c.Request.Context(), body.Name, body.Content); err != nil {
			status, message := uploadFailure(err)
			c.JSON(status, gin.H{"error": message})
			return
		}
		saved, err := h.readSynced(body.Name)
		if err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": saveFailedMessage})
			return
		}
		c.JSON(http.StatusOK, gin.H{"digest": saved.Digest})
	})
}

func syncedName(name string) bool {
	return !strings.HasPrefix(name, ".") && strings.HasSuffix(strings.ToLower(name), ".json")
}

func (h *Handler) readSynced(name string) (syncedAccount, error) {
	data, err := os.ReadFile(filepath.Join(h.cfg.AuthDir, name))
	if err != nil {
		return syncedAccount{}, err
	}
	digest, err := contentDigest(data)
	return syncedAccount{Name: name, Digest: digest, Content: data}, err
}

// contentDigest does not depend on the order of the fields or on spaces.
func contentDigest(data []byte) (string, error) {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var content map[string]any
	if err := decoder.Decode(&content); err != nil {
		return "", err
	}
	canonical, err := json.Marshal(content)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(canonical)
	return hex.EncodeToString(sum[:]), nil
}

func textField(from map[string]any, key string) string {
	text, _ := from[key].(string)
	return text
}
