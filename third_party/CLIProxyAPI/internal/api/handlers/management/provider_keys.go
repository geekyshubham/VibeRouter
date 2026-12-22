package management

import (
	"encoding/json"
	"errors"
	"maps"
	"net/http"
	"strconv"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
)

// kiroBridgeAPIKey marks the claude-api-key entry VibeRouter writes to reach Kiro (see
// ConfigComposer.swift). It is not the user's key, so lists leave it out and writes keep it.
const kiroBridgeAPIKey = "viberouter-kiro"

const invalidBodyMessage = "The request could not be read. Check the values and try again."

// providerKeyList describes one of the saved API key lists, so all four behave the same.
type providerKeyList[T any] struct {
	entries   func(*config.Config) *[]T
	fields    func(*T) (key, baseURL *string, headers map[string]string)
	normalize func(*T)
	sanitize  func(*config.Config)
}

var (
	geminiKeyList = providerKeyList[config.GeminiKey]{
		entries: func(cfg *config.Config) *[]config.GeminiKey { return &cfg.GeminiKey },
		fields: func(e *config.GeminiKey) (*string, *string, map[string]string) {
			return &e.APIKey, &e.BaseURL, e.Headers
		},
		normalize: func(e *config.GeminiKey) {
			e.APIKey = strings.TrimSpace(e.APIKey)
			e.BaseURL = strings.TrimSpace(e.BaseURL)
		},
		sanitize: (*config.Config).SanitizeGeminiKeys,
	}
	claudeKeyList = providerKeyList[config.ClaudeKey]{
		entries: func(cfg *config.Config) *[]config.ClaudeKey { return &cfg.ClaudeKey },
		fields: func(e *config.ClaudeKey) (*string, *string, map[string]string) {
			return &e.APIKey, &e.BaseURL, e.Headers
		},
		normalize: normalizeClaudeKey,
		sanitize:  (*config.Config).SanitizeClaudeKeys,
	}
	codexKeyList = providerKeyList[config.CodexKey]{
		entries: func(cfg *config.Config) *[]config.CodexKey { return &cfg.CodexKey },
		fields: func(e *config.CodexKey) (*string, *string, map[string]string) {
			return &e.APIKey, &e.BaseURL, e.Headers
		},
		normalize: normalizeCodexKey,
		sanitize:  (*config.Config).SanitizeCodexKeys,
	}
	vertexKeyList = providerKeyList[config.VertexCompatKey]{
		entries: func(cfg *config.Config) *[]config.VertexCompatKey { return &cfg.VertexCompatAPIKey },
		fields: func(e *config.VertexCompatKey) (*string, *string, map[string]string) {
			return &e.APIKey, &e.BaseURL, e.Headers
		},
		normalize: normalizeVertexCompatKey,
		sanitize:  (*config.Config).SanitizeVertexCompatKeys,
	}
)

// split separates the user's entries from VibeRouter's own. Indexes in requests count only the former.
func (l providerKeyList[T]) split(entries []T) (own, bridge []T) {
	for _, entry := range entries {
		if key, _, _ := l.fields(&entry); *key == kiroBridgeAPIKey {
			bridge = append(bridge, entry)
		} else {
			own = append(own, entry)
		}
	}
	return own, bridge
}

// complete checks a submitted entry and restores secrets that were sent back masked. A secret
// is only restored for the address it was saved with, so it cannot be sent somewhere else by
// someone who has seen just the masked form.
func (l providerKeyList[T]) complete(entry *T, saved []T) error {
	l.normalize(entry)
	key, baseURL, headers := l.fields(entry)
	switch *key {
	case "":
		return errors.New("Enter an API key.")
	case kiroBridgeAPIKey:
		return errors.New("VibeRouter uses that key itself. Enter your own API key.")
	}
	var keys []string
	savedHeaders := map[string][]string{}
	for i := range saved {
		savedKey, savedURL, savedHeader := l.fields(&saved[i])
		if *savedURL != *baseURL {
			continue
		}
		keys = append(keys, *savedKey)
		for name, value := range savedHeader {
			savedHeaders[name] = append(savedHeaders[name], value)
		}
	}
	full, err := unmask(*key, keys)
	if err != nil {
		return err
	}
	*key = full
	return unmaskHeaders(headers, savedHeaders)
}

// save replaces the user's entries and writes the config. The caller holds h.mu.
func (l providerKeyList[T]) save(h *Handler, c *gin.Context, own []T) {
	current := l.entries(h.cfg)
	_, bridge := l.split(*current)
	next := append(append([]T(nil), own...), bridge...)

	// Loading a config drops entries it cannot use. Do that on a copy first, so the user
	// hears about it instead of losing a key.
	cleaned := &config.Config{}
	*l.entries(cleaned) = append([]T(nil), next...)
	l.sanitize(cleaned)
	if len(*l.entries(cleaned)) != len(next) {
		c.JSON(http.StatusBadRequest, gin.H{"error": "The same key is listed twice. Remove one and save again."})
		return
	}

	previous := *current
	*current = *l.entries(cleaned)
	if !h.persistLocked(c) {
		*current = previous
	}
}

func (l providerKeyList[T]) put(h *Handler, c *gin.Context) {
	var submitted []T
	if !readList(c, &submitted) {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	saved, _ := l.split(*l.entries(h.cfg))
	own, _ := l.split(submitted)
	for i := range own {
		if err := l.complete(&own[i], saved); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
			return
		}
	}
	l.save(h, c, own)
}

// post adds one entry and leaves the others as they are.
func (l providerKeyList[T]) post(h *Handler, c *gin.Context) {
	var entry T
	if err := c.ShouldBindJSON(&entry); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	own, _ := l.split(*l.entries(h.cfg))
	if err := l.complete(&entry, nil); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	key, baseURL, _ := l.fields(&entry)
	for i := range own {
		if savedKey, savedURL, _ := l.fields(&own[i]); *savedKey == *key && *savedURL == *baseURL {
			c.JSON(http.StatusBadRequest, gin.H{"error": "This key is already saved."})
			return
		}
	}
	l.save(h, c, append(own, entry))
}

// patch changes only the fields given in "value" of the entry named by "index" or "match".
func (l providerKeyList[T]) patch(h *Handler, c *gin.Context) {
	var body struct {
		Index *int                       `json:"index"`
		Match string                     `json:"match"`
		Value map[string]json.RawMessage `json:"value"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || len(body.Value) == 0 {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	own, _ := l.split(*l.entries(h.cfg))
	target := -1
	if body.Index != nil && *body.Index >= 0 && *body.Index < len(own) {
		target = *body.Index
	} else if match := strings.TrimSpace(body.Match); match != "" {
		matches := l.find(own, match, nil)
		if len(matches) > 1 {
			c.JSON(http.StatusBadRequest, gin.H{"error": ambiguousKeyMessage})
			return
		}
		if len(matches) == 1 {
			target = matches[0]
		}
	}
	if target < 0 {
		c.JSON(http.StatusNotFound, gin.H{"error": keyNotFoundMessage})
		return
	}
	// Start from the masked entry: complete then restores the secrets unless the address changed.
	changed, err := overlay(own[target], map[string]json.RawMessage{})
	if err == nil {
		key, _, headers := l.fields(&changed)
		*key = maskSecret(*key)
		maskHeadersInPlace(headers)
		changed, err = overlay(changed, body.Value)
	}
	if err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	if err = l.complete(&changed, own[target:target+1]); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	own[target] = changed
	l.save(h, c, own)
}

func (l providerKeyList[T]) delete(h *Handler, c *gin.Context) {
	h.mu.Lock()
	defer h.mu.Unlock()
	own, _ := l.split(*l.entries(h.cfg))
	var remove []int
	if key := strings.TrimSpace(c.Query("api-key")); key != "" {
		var baseURL *string
		if raw, ok := c.GetQuery("base-url"); ok {
			trimmed := strings.TrimSpace(raw)
			baseURL = &trimmed
		}
		remove = l.find(own, key, baseURL)
		if baseURL == nil && len(remove) > 1 {
			c.JSON(http.StatusBadRequest, gin.H{"error": ambiguousKeyMessage})
			return
		}
	} else if index, err := strconv.Atoi(c.Query("index")); err == nil && index >= 0 && index < len(own) {
		remove = []int{index}
	}
	if len(remove) == 0 {
		c.JSON(http.StatusNotFound, gin.H{"error": keyNotFoundMessage})
		return
	}
	kept := make([]T, 0, len(own))
	for i := range own {
		if len(remove) > 0 && remove[0] == i {
			remove = remove[1:]
			continue
		}
		kept = append(kept, own[i])
	}
	l.save(h, c, kept)
}

const (
	keyNotFoundMessage  = "That key is no longer saved. Refresh the page."
	ambiguousKeyMessage = "More than one saved key matches. Include its base URL."
)

// find returns the entries whose key is given in full or masked.
func (l providerKeyList[T]) find(entries []T, key string, baseURL *string) []int {
	var found []int
	for i := range entries {
		savedKey, savedURL, _ := l.fields(&entries[i])
		if (*savedKey == key || maskSecret(*savedKey) == key) && (baseURL == nil || *savedURL == *baseURL) {
			found = append(found, i)
		}
	}
	return found
}

// readList accepts a JSON array or {"items": [...]}.
func readList[T any](c *gin.Context, out *[]T) bool {
	data, err := c.GetRawData()
	if err == nil {
		if err = json.Unmarshal(data, out); err != nil {
			var wrapped struct {
				Items *[]T `json:"items"`
			}
			if err = json.Unmarshal(data, &wrapped); err == nil && wrapped.Items != nil {
				*out = *wrapped.Items
				return true
			}
			err = errors.New("no list")
		}
	}
	if err != nil || *out == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return false
	}
	return true
}

// overlay returns entry with the given JSON fields replaced. Null means unchanged.
func overlay[T any](entry T, changes map[string]json.RawMessage) (T, error) {
	var out T
	data, err := json.Marshal(entry)
	if err != nil {
		return out, err
	}
	merged := map[string]json.RawMessage{}
	if err = json.Unmarshal(data, &merged); err != nil {
		return out, err
	}
	for name, value := range changes {
		if string(value) != "null" {
			merged[name] = value
		}
	}
	if data, err = json.Marshal(merged); err != nil {
		return out, err
	}
	err = json.Unmarshal(data, &out)
	return out, err
}

const maskMarker = "..."

// maskSecret shows just enough of a key to recognise it. The full key never leaves the
// server once it is saved.
func maskSecret(secret string) string {
	switch {
	case secret == "":
		return ""
	case len(secret) >= 16:
		return secret[:4] + maskMarker + secret[len(secret)-4:]
	case len(secret) >= 8:
		return maskMarker + secret[len(secret)-2:]
	default:
		return maskMarker
	}
}

// unmask turns a masked key back into the saved one it stands for.
func unmask(value string, saved []string) (string, error) {
	if !strings.Contains(value, maskMarker) {
		return value, nil
	}
	found := ""
	for _, secret := range saved {
		if secret == value {
			return value, nil
		}
		if maskSecret(secret) == value && secret != found {
			if found != "" {
				return "", errors.New("Two saved keys look alike. Enter the full key.")
			}
			found = secret
		}
	}
	if found == "" {
		return "", errors.New("Enter the full key.")
	}
	return found, nil
}

func isSecretHeader(name string) bool {
	name = strings.ToLower(name)
	for _, part := range []string{"auth", "key", "token", "secret", "cookie"} {
		if strings.Contains(name, part) {
			return true
		}
	}
	return false
}

func maskHeaders(headers map[string]string) map[string]string {
	out := maps.Clone(headers)
	maskHeadersInPlace(out)
	return out
}

func maskHeadersInPlace(headers map[string]string) {
	for name, value := range headers {
		if isSecretHeader(name) {
			headers[name] = maskSecret(value)
		}
	}
}

func unmaskHeaders(headers map[string]string, saved map[string][]string) error {
	for name, value := range headers {
		if !isSecretHeader(name) {
			continue
		}
		full, err := unmask(value, saved[name])
		if err != nil {
			return errors.New("Enter the full value of the " + name + " header.")
		}
		headers[name] = full
	}
	return nil
}

func (h *Handler) GetGeminiKeys(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"gemini-api-key": h.geminiKeysWithAuthIndex()})
}
func (h *Handler) PutGeminiKeys(c *gin.Context)   { geminiKeyList.put(h, c) }
func (h *Handler) PostGeminiKey(c *gin.Context)   { geminiKeyList.post(h, c) }
func (h *Handler) PatchGeminiKey(c *gin.Context)  { geminiKeyList.patch(h, c) }
func (h *Handler) DeleteGeminiKey(c *gin.Context) { geminiKeyList.delete(h, c) }

func (h *Handler) GetClaudeKeys(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"claude-api-key": h.claudeKeysWithAuthIndex()})
}
func (h *Handler) PutClaudeKeys(c *gin.Context)   { claudeKeyList.put(h, c) }
func (h *Handler) PostClaudeKey(c *gin.Context)   { claudeKeyList.post(h, c) }
func (h *Handler) PatchClaudeKey(c *gin.Context)  { claudeKeyList.patch(h, c) }
func (h *Handler) DeleteClaudeKey(c *gin.Context) { claudeKeyList.delete(h, c) }

func (h *Handler) GetCodexKeys(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"codex-api-key": h.codexKeysWithAuthIndex()})
}
func (h *Handler) PutCodexKeys(c *gin.Context)   { codexKeyList.put(h, c) }
func (h *Handler) PostCodexKey(c *gin.Context)   { codexKeyList.post(h, c) }
func (h *Handler) PatchCodexKey(c *gin.Context)  { codexKeyList.patch(h, c) }
func (h *Handler) DeleteCodexKey(c *gin.Context) { codexKeyList.delete(h, c) }

func (h *Handler) GetVertexCompatKeys(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"vertex-api-key": h.vertexCompatKeysWithAuthIndex()})
}
func (h *Handler) PutVertexCompatKeys(c *gin.Context)   { vertexKeyList.put(h, c) }
func (h *Handler) PostVertexCompatKey(c *gin.Context)   { vertexKeyList.post(h, c) }
func (h *Handler) PatchVertexCompatKey(c *gin.Context)  { vertexKeyList.patch(h, c) }
func (h *Handler) DeleteVertexCompatKey(c *gin.Context) { vertexKeyList.delete(h, c) }
