package management

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"
	"unicode"

	"github.com/gin-gonic/gin"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/quota"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

// everyModel in a provider's excluded models switches the provider off.
const everyModel = "*"

// keyFileProvider is the type of a file that only holds the API key of a provider in the
// configuration. That provider is listed by its own name.
const keyFileProvider = "openai-compat"

const (
	providerExistsMessage = "A provider with this name is already saved."
	noModelListMessage    = "That address did not return a list of models. Check it and the key."

	modelListTimeout = 10 * time.Second
	maxModelList     = 5 << 20
	maxProviderName  = 60
)

type providerEntry struct {
	ID       string `json:"id"`
	Label    string `json:"label"`
	Kind     string `json:"kind"` // account or compatible
	Accounts int    `json:"accounts"`
	Ready    int    `json:"ready"`
	Disabled bool   `json:"disabled"`
}

func providerOff(cfg *config.Config, provider string) bool {
	return cfg != nil && slices.Contains(cfg.OAuthExcludedModels[strings.ToLower(provider)], everyModel)
}

// GetProviders lists the providers that have accounts, and the ones the owner added by address.
//
// GET /v0/management/providers
func (h *Handler) GetProviders(c *gin.Context) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := time.Now()
	accounts, compatible := map[string]*providerEntry{}, map[string]int{}
	if h.authManager != nil {
		for _, auth := range h.authManager.List() {
			ready := !auth.Disabled && auth.ReadyFor("", now)
			if name := authAttribute(auth, "compat_name"); name != "" {
				if ready {
					compatible[strings.ToLower(name)]++
				}
				continue
			}
			if !listed(auth) {
				continue
			}
			id := strings.ToLower(strings.TrimSpace(auth.Provider))
			if id == keyFileProvider {
				continue
			}
			entry := accounts[id]
			if entry == nil {
				entry = &providerEntry{ID: id, Label: quota.Label(id), Kind: "account", Disabled: providerOff(h.cfg, id)}
				accounts[id] = entry
			}
			entry.Accounts++
			if ready && !entry.Disabled {
				entry.Ready++
			}
		}
	}
	out := []providerEntry{}
	for _, entry := range accounts {
		out = append(out, *entry)
	}
	slices.SortFunc(out, func(a, b providerEntry) int { return strings.Compare(a.Label, b.Label) })
	for _, saved := range h.cfg.OpenAICompatibility {
		entry := providerEntry{ID: saved.Name, Label: quota.Label(saved.Name), Kind: "compatible", Accounts: len(saved.APIKeyEntries), Disabled: saved.Disabled}
		if !saved.Disabled {
			entry.Ready = min(compatible[strings.ToLower(saved.Name)], max(entry.Accounts, 1))
		}
		out = append(out, entry)
	}
	c.JSON(http.StatusOK, gin.H{"providers": out})
}

// PatchProviderStatus switches a provider on or off. Its accounts and other excluded models
// stay as they are.
//
// PATCH /v0/management/providers/status {"provider": "claude", "disabled": true}
func (h *Handler) PatchProviderStatus(c *gin.Context) {
	var body struct {
		Provider string `json:"provider"`
		Disabled *bool  `json:"disabled"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || body.Disabled == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Say which provider to turn on or off."})
		return
	}
	name := strings.TrimSpace(body.Provider)
	h.mu.Lock()
	defer h.mu.Unlock()
	if id := h.accountProviderLocked(name); id != "" {
		h.switchAccountsLocked(c, id, *body.Disabled)
		return
	}
	entries := slices.Clone(h.cfg.OpenAICompatibility)
	i := slices.IndexFunc(entries, func(e config.OpenAICompatibility) bool { return strings.EqualFold(e.Name, name) })
	if i < 0 || name == "" {
		c.JSON(http.StatusNotFound, gin.H{"error": "That provider was not found. Refresh the page."})
		return
	}
	entries[i].Disabled = *body.Disabled
	h.saveOpenAICompat(c, entries)
}

// accountProviderLocked returns the id the configuration uses for a provider with accounts.
func (h *Handler) accountProviderLocked(name string) string {
	id := strings.ToLower(name)
	names := []string{id, map[string]string{"gemini": "gemini-cli", "grok": "xai"}[id]}
	if h.authManager != nil {
		for _, auth := range h.authManager.List() {
			provider := strings.ToLower(strings.TrimSpace(auth.Provider))
			if provider != "" && slices.Contains(names, provider) && listed(auth) {
				return provider
			}
		}
	}
	for _, one := range names { // switched off before its last account was removed
		if one != "" && providerOff(h.cfg, one) {
			return one
		}
	}
	return ""
}

func (h *Handler) switchAccountsLocked(c *gin.Context, provider string, off bool) {
	previous := h.cfg.OAuthExcludedModels
	next := map[string][]string{} // a new map, because the server reads the old one meanwhile
	for name, models := range previous {
		next[name] = models
	}
	models := slices.DeleteFunc(slices.Clone(previous[provider]), func(model string) bool { return model == everyModel })
	if off {
		models = append(models, everyModel)
	}
	if next[provider] = models; len(models) == 0 {
		delete(next, provider)
	}
	h.cfg.OAuthExcludedModels = next
	if !h.persistLocked(c) {
		h.cfg.OAuthExcludedModels = previous
	}
}

// compatibleRequest describes a provider with an OpenAI-style API.
type compatibleRequest struct {
	Name    string                            `json:"name"`
	BaseURL string                            `json:"base-url"`
	APIKey  string                            `json:"api-key"`
	Headers map[string]string                 `json:"headers"`
	Models  []config.OpenAICompatibilityModel `json:"models"`
}

func validBaseURL(raw string) (string, error) {
	raw = strings.TrimRight(strings.TrimSpace(raw), "/")
	address, err := url.Parse(raw)
	if err != nil || (address.Scheme != "https" && address.Scheme != "http") || address.Host == "" || address.User != nil ||
		address.RawQuery != "" || address.Fragment != "" {
		return "", errors.New("Enter the provider's full address, starting with https://.")
	}
	return raw, nil
}

func hasControl(text string) bool { return strings.ContainsFunc(text, unicode.IsControl) }

// PostOpenAICompat adds one provider and leaves the others alone.
//
// POST /v0/management/openai-compatibility
func (h *Handler) PostOpenAICompat(c *gin.Context) {
	var body compatibleRequest
	if err := c.ShouldBindJSON(&body); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	refuse := func(status int, message string) { c.JSON(status, gin.H{"error": message}) }
	entry := config.OpenAICompatibility{Name: strings.TrimSpace(body.Name), Headers: body.Headers, Models: []config.OpenAICompatibilityModel{}}
	if entry.Name == "" || hasControl(entry.Name) || len([]rune(entry.Name)) > maxProviderName {
		refuse(http.StatusBadRequest, "Enter a name for the provider, at most 60 characters long.")
		return
	}
	var err error
	if entry.BaseURL, err = validBaseURL(body.BaseURL); err != nil {
		refuse(http.StatusBadRequest, err.Error())
		return
	}
	if key := strings.TrimSpace(body.APIKey); key != "" {
		entry.APIKeyEntries = []config.OpenAICompatibilityAPIKey{{APIKey: key}}
	}
	for _, model := range body.Models {
		model.Name, model.Alias = strings.TrimSpace(model.Name), strings.TrimSpace(model.Alias)
		if model.Alias == "" {
			model.Alias = model.Name
		}
		if model.Name != "" {
			entry.Models = append(entry.Models, model)
		}
	}
	// An account's provider under the same name would answer for this one.
	if builtInProvider(entry.Name) {
		refuse(http.StatusConflict, "This name belongs to a built-in provider. Choose another name.")
		return
	}

	h.mu.Lock()
	defer h.mu.Unlock()
	saved := h.cfg.OpenAICompatibility
	if slices.ContainsFunc(saved, func(e config.OpenAICompatibility) bool { return strings.EqualFold(e.Name, entry.Name) }) {
		refuse(http.StatusConflict, providerExistsMessage)
		return
	}
	if err = completeOpenAICompat(&entry, saved); err != nil {
		refuse(http.StatusBadRequest, err.Error())
		return
	}
	h.saveOpenAICompat(c, append(slices.Clone(saved), entry))
}

func builtInProvider(name string) bool {
	return slices.Contains([]string{
		"claude", "codex", "gemini", "gemini-cli", "antigravity", "vertex", "aistudio", "kimi", "kiro", "xai", "openai-compatibility",
	}, strings.ToLower(name))
}

// PostOpenAICompatModels asks a provider which models it has, before or after it was saved.
//
// POST /v0/management/openai-compatibility/models {"base-url": "...", "api-key": "..."} or {"name": "..."}
func (h *Handler) PostOpenAICompatModels(c *gin.Context) {
	var body compatibleRequest
	if err := c.ShouldBindJSON(&body); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	transport := h.accountTransport(nil)
	if name := strings.TrimSpace(body.Name); name != "" && strings.TrimSpace(body.BaseURL) == "" {
		_, cfg := h.state()
		i := slices.IndexFunc(cfg.OpenAICompatibility, func(e config.OpenAICompatibility) bool { return strings.EqualFold(e.Name, name) })
		if i < 0 {
			c.JSON(http.StatusNotFound, gin.H{"error": providerNotFoundMessage})
			return
		}
		saved := cfg.OpenAICompatibility[i]
		body.BaseURL, body.Headers, body.APIKey = saved.BaseURL, saved.Headers, ""
		if len(saved.APIKeyEntries) > 0 {
			body.APIKey = saved.APIKeyEntries[0].APIKey
			transport = h.accountTransport(&coreauth.Auth{ProxyURL: saved.APIKeyEntries[0].ProxyURL})
		}
	}
	base, err := validBaseURL(body.BaseURL)
	if err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	models, err := listModels(c.Request.Context(), transport, base, strings.TrimSpace(body.APIKey), body.Headers)
	if err != nil {
		c.JSON(http.StatusBadGateway, gin.H{"error": noModelListMessage})
		return
	}
	c.JSON(http.StatusOK, gin.H{"models": models})
}

var errNoModelList = errors.New("no list of models")

func listModels(ctx context.Context, transport http.RoundTripper, base, key string, headers map[string]string) ([]string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/models", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "VibeRouter/1.0")
	if key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	client := &http.Client{
		Timeout: modelListTimeout, Transport: transport,
		// The key must not follow a redirect to another host, or to an open connection.
		CheckRedirect: func(next *http.Request, via []*http.Request) error {
			if len(via) > 5 || next.URL.Host != req.URL.Host || next.URL.Scheme != req.URL.Scheme {
				return errNoModelList
			}
			return nil
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxModelList+1))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK || len(data) > maxModelList {
		return nil, errNoModelList
	}
	type entry struct{ ID, Name string }
	var list []entry
	if json.Unmarshal(data, &list) != nil { // most send an object around the list
		var body struct{ Data, Models []entry }
		if err = json.Unmarshal(data, &body); err != nil {
			return nil, err
		}
		if list = body.Data; list == nil {
			list = body.Models
		}
	}
	if list == nil {
		return nil, errNoModelList
	}
	models := []string{}
	for _, one := range list {
		id := one.ID
		if id == "" {
			id = one.Name
		}
		if id != "" && !slices.Contains(models, id) {
			models = append(models, id)
		}
	}
	return models, nil
}
