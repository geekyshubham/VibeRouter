package pricing

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"strings"
)

// Source is a list of prices on the internet.
type Source struct{ Name, URL string }

var (
	modelsDev  = Source{"models.dev", "https://models.dev"}
	openRouter = Source{"OpenRouter", "https://openrouter.ai/models"}
)

// backupURL is read when the feed cannot be: a hundredth of its size, on another network.
const backupURL = "https://openrouter.ai/api/v1/models"

// listPriceVendors are the ones OpenRouter sells at the vendor's own list price. For an open model
// it names its cheapest host instead, and for Gemini a price with a surcharge.
var listPriceVendors = map[string]string{"anthropic": "anthropic", "openai": "openai", "x-ai": "xai"}

// parseOpenRouter reads the prices of the vendors above, and apart from them those of all others.
func parseOpenRouter(r io.Reader) (vendors, others map[string]Rate, err error) {
	var list struct {
		Data []struct {
			ID      string         `json:"id"`
			Pricing map[string]any `json:"pricing"`
		} `json:"data"`
	}
	if err = json.NewDecoder(io.LimitReader(r, maxFeedBytes)).Decode(&list); err != nil {
		return nil, nil, fmt.Errorf("read the second price list: %w", err)
	}
	vendors, others = map[string]Rate{}, map[string]Rate{}
	vendorOffers, otherOffers := map[string]offer{}, map[string]offer{}
	for _, model := range list.Data {
		vendor, name, ok := strings.Cut(model.ID, "/")
		// "~openai/..." is an alias, and "...:batch" or "...:free" is another product.
		if !ok || strings.HasPrefix(vendor, "~") || strings.Contains(name, ":") {
			continue
		}
		cost := perMillion(model.Pricing)
		if input, okIn := number(cost["input"]); !okIn || input <= 0 {
			continue // free, or "depends on the model it picks"
		}
		if owner := listPriceVendors[vendor]; owner != "" && !strings.HasPrefix(name, "gpt-oss") {
			addOffer(vendors, vendorOffers, owner, name, cost)
		} else {
			addOffer(others, otherOffers, "openrouter", name, cost)
		}
	}
	if len(vendors) == 0 {
		return nil, nil, errors.New("the second price list holds no prices")
	}
	return vendors, others, nil
}

// perMillion turns OpenRouter's dollars per token into an entry of the feed.
func perMillion(pricing map[string]any) map[string]any {
	cost := map[string]any{}
	for theirs, ours := range map[string]string{"prompt": "input", "completion": "output", "input_cache_read": "cache_read", "input_cache_write": "cache_write"} {
		if v, ok := number(pricing[theirs]); ok {
			cost[ours] = math.Round(v*1e12) / 1e6
		}
	}
	overrides, _ := pricing["overrides"].([]any)
	var tiers []any
	for _, item := range overrides {
		override, _ := item.(map[string]any)
		if above, ok := number(override["min_prompt_tokens"]); ok {
			tier := perMillion(override)
			tier["tier"] = map[string]any{"type": "context", "size": above}
			tiers = append(tiers, tier)
		}
	}
	if tiers != nil {
		cost["tiers"] = tiers
	}
	return cost
}

// withBackup brings saved prices up to date. A saved price that is still right stays, because the
// feed says more about it, and the prices of others only fill gaps.
func withBackup(saved, vendors, others map[string]Rate) map[string]Rate {
	out := make(map[string]Rate, len(saved)+len(vendors))
	maps.Copy(out, saved)
	for key, rate := range vendors {
		if old, ok := saved[key]; !ok || old.Input != rate.Input || old.Output != rate.Output {
			out[key] = rate
		}
	}
	for key, rate := range others {
		if _, known := out[key]; known {
			continue
		}
		if _, known := builtinRate(key); !known {
			out[key] = rate
		}
	}
	return out
}
