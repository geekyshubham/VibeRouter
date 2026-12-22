package management

import (
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/modelpolicy"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/registry"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

// normalizeModelIDs trims, lowercases for dedup purposes keeps original case,
// and drops empty entries while preserving the caller's order.
func normalizeModelIDs(ids []string) []string {
	out := make([]string, 0, len(ids))
	seen := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		trimmed := strings.TrimSpace(id)
		if trimmed == "" {
			continue
		}
		key := strings.ToLower(trimmed)
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, trimmed)
	}
	return out
}

// syncRoutingPolicy pushes the mutated routing config into the live policy
// snapshot and drops cached model listings so /v1/models reflects it at once.
func (h *Handler) syncRoutingPolicy() {
	modelpolicy.Sync(h.cfg.Routing.ModelPriority, h.cfg.Routing.DisabledModels, h.cfg.Routing.ModelFailover)
	registry.GetGlobalRegistry().InvalidateAvailableModelsCache()
}

// GetModelRouting returns the model catalog plus the routing policy in one
// payload for the control panel: which models exist, who serves them, their
// availability, and the user's priority / disabled / failover settings.
func (h *Handler) GetModelRouting(c *gin.Context) {
	catalog := registry.GetGlobalRegistry().ModelCatalog()
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.authManager != nil {
		ready := readyAccounts(h.authManager.List(), time.Now())
		for i := range catalog {
			catalog[i].Available = ready[strings.ToLower(catalog[i].ID)]
		}
	}
	c.JSON(http.StatusOK, gin.H{
		"models":          catalog,
		"model-priority":  append([]string(nil), h.cfg.Routing.ModelPriority...),
		"disabled-models": append([]string(nil), h.cfg.Routing.DisabledModels...),
		"model-failover":  h.cfg.Routing.ModelFailover,
	})
}

// readyAccounts counts, per model, the accounts that can serve it now. The registry alone
// does not know that an account's sign-in has failed.
func readyAccounts(auths []*coreauth.Auth, now time.Time) map[string]int {
	ready := map[string]int{}
	for _, auth := range auths {
		for _, model := range registry.GetGlobalRegistry().GetModelsForClient(auth.ID) {
			if auth.ReadyFor(model.ID, now) {
				ready[strings.ToLower(model.ID)]++
			}
		}
	}
	return ready
}

// readModelIDList accepts either a raw JSON array of model IDs or
// {"value": [...]} / {"items": [...]} bodies.
func readModelIDList(c *gin.Context) ([]string, bool) {
	data, err := c.GetRawData()
	if err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return nil, false
	}
	var arr []string
	if err := json.Unmarshal(data, &arr); err == nil {
		return arr, true
	}
	var obj struct {
		Value []string `json:"value"`
		Items []string `json:"items"`
	}
	if err := json.Unmarshal(data, &obj); err == nil {
		if obj.Value != nil {
			return obj.Value, true
		}
		if obj.Items != nil {
			return obj.Items, true
		}
	}
	c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
	return nil, false
}

// GetModelPriority returns the user-ordered model priority list.
func (h *Handler) GetModelPriority(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"model-priority": append([]string(nil), h.cfg.Routing.ModelPriority...)})
}

// PutModelPriority replaces the model priority order. Models the proxy does
// not know are kept as-is so ordering can be prepared before an account is
// added.
func (h *Handler) PutModelPriority(c *gin.Context) {
	ids, ok := readModelIDList(c)
	if !ok {
		return
	}
	h.mu.Lock()
	h.cfg.Routing.ModelPriority = normalizeModelIDs(ids)
	h.syncRoutingPolicy()
	h.persistLocked(c)
	h.mu.Unlock()
}

// GetDisabledModels returns models excluded from serving.
func (h *Handler) GetDisabledModels(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"disabled-models": append([]string(nil), h.cfg.Routing.DisabledModels...)})
}

// PutDisabledModels replaces the disabled-model list. A disabled model keeps its place in
// the priority list and is skipped there, so turning it back on restores the order.
func (h *Handler) PutDisabledModels(c *gin.Context) {
	ids, ok := readModelIDList(c)
	if !ok {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	h.saveDisabledModels(c, normalizeModelIDs(ids))
}

// PatchDisabledModels turns the given models on or off and leaves the others alone.
func (h *Handler) PatchDisabledModels(c *gin.Context) {
	var body struct {
		Model    string   `json:"model"`
		Models   []string `json:"models"`
		Disabled *bool    `json:"disabled"`
	}
	err := c.ShouldBindJSON(&body)
	ids := normalizeModelIDs(append(body.Models, body.Model))
	if err != nil || body.Disabled == nil || len(ids) == 0 {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Say which models to turn on or off."})
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	next := make([]string, 0, len(h.cfg.Routing.DisabledModels)+len(ids))
	for _, id := range h.cfg.Routing.DisabledModels {
		if !slices.ContainsFunc(ids, func(changed string) bool { return strings.EqualFold(changed, id) }) {
			next = append(next, id)
		}
	}
	if *body.Disabled {
		next = append(next, ids...)
	}
	h.saveDisabledModels(c, next)
}

func (h *Handler) saveDisabledModels(c *gin.Context, ids []string) {
	previous := h.cfg.Routing.DisabledModels
	h.cfg.Routing.DisabledModels = ids
	if !h.persistLocked(c) {
		h.cfg.Routing.DisabledModels = previous
	}
	h.syncRoutingPolicy()
}

// GetModelFailover returns whether exhausted models fall back down the
// priority list.
func (h *Handler) GetModelFailover(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"model-failover": h.cfg.Routing.ModelFailover})
}

// PutModelFailover enables or disables model failover on exhaustion.
func (h *Handler) PutModelFailover(c *gin.Context) {
	var body struct {
		Value *bool `json:"value"`
	}
	if err := c.ShouldBindJSON(&body); err != nil || body.Value == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	h.mu.Lock()
	h.cfg.Routing.ModelFailover = *body.Value
	h.syncRoutingPolicy()
	h.persistLocked(c)
	h.mu.Unlock()
}
