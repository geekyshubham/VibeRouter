package management

import (
	"net/http"
	"slices"
	"time"

	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/pricing"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/registry"
)

type modelPriceTier struct {
	AbovePromptTokens int64    `json:"above_prompt_tokens"`
	Input             float64  `json:"input"`
	Output            float64  `json:"output"`
	CacheRead         float64  `json:"cache_read"`
	CacheWrite        *float64 `json:"cache_write"`
	CacheWrite1h      *float64 `json:"cache_write_1h"`
}

type modelPrice struct {
	Input        float64          `json:"input"`
	Output       float64          `json:"output"`
	CacheRead    float64          `json:"cache_read"`
	CacheWrite   *float64         `json:"cache_write"`
	CacheWrite1h *float64         `json:"cache_write_1h"`
	ImageOutput  *float64         `json:"image_output"`
	From         string           `json:"from"`
	Tiers        []modelPriceTier `json:"tiers"`
}

// GetPricing lists the price in force now for every model in /routing/models, under the same ids.
func (h *Handler) GetPricing(c *gin.Context) {
	if u := usageReady(c); u != nil {
		c.JSON(http.StatusOK, h.pricingBody(u.prices))
	}
}

// RefreshPricing fetches the price list now.
func (h *Handler) RefreshPricing(c *gin.Context) {
	u := usageReady(c)
	if u == nil {
		return
	}
	if err := u.prices.Refresh(c.Request.Context()); err != nil {
		log.WithError(err).Warn("the price list could not be updated")
		c.JSON(http.StatusBadGateway, gin.H{"error": pricing.ErrUnreachable.Error()})
		return
	}
	c.JSON(http.StatusOK, h.pricingBody(u.prices))
}

func (h *Handler) pricingBody(prices *pricing.Book) gin.H {
	models, unpriced, now := map[string]modelPrice{}, []string{}, time.Now()
	for _, model := range registry.GetGlobalRegistry().ModelCatalog() {
		quote, ok := prices.Find(model.ID, now)
		if !ok {
			unpriced = append(unpriced, model.ID)
			continue
		}
		entry := modelPrice{
			Input: quote.Input, Output: quote.Output, CacheRead: quote.CacheRead, CacheWrite: quote.CacheWrite, CacheWrite1h: quote.CacheWrite1h,
			ImageOutput: quote.ImageOutput, From: quote.From, Tiers: []modelPriceTier{},
		}
		for _, t := range quote.Tiers {
			entry.Tiers = append(entry.Tiers, modelPriceTier{
				AbovePromptTokens: t.Above, Input: t.Input, Output: t.Output, CacheRead: t.CacheRead, CacheWrite: t.CacheWrite, CacheWrite1h: t.CacheWrite1h,
			})
		}
		models[model.ID] = entry
	}
	slices.Sort(unpriced)

	fetchedAt, failed := prices.Status()
	source := prices.Source()
	updatedAt, problem := "", ""
	if !fetchedAt.IsZero() {
		updatedAt = fetchedAt.UTC().Format(time.RFC3339)
	}
	if failed {
		problem = pricing.ErrUnreachable.Error()
	}
	_, settings := h.ConsoleData()
	return gin.H{
		"currency": "USD", "per_tokens": 1_000_000, "auto_update": settings != nil && settings.Get().PricesAutoUpdate, "updated_at": updatedAt,
		"source": gin.H{"name": source.Name, "url": source.URL}, "builtin_checked_on": pricing.BuiltinCheckedOn, "error": problem,
		"models": models, "unpriced": unpriced,
	}
}
