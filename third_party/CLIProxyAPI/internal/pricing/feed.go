package pricing

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
)

// The feed is models.dev, the community list OpenCode also uses: {provider: {models: {id: {cost}}}}.
const (
	feedURL      = "https://models.dev/api.json"
	maxFeedBytes = 32 << 20
)

var familyOwners = []struct{ prefix, owner string }{
	{"gpt-", "openai"}, {"chatgpt-", "openai"}, {"codex-", "openai"},
	{"o1", "openai"}, {"o3", "openai"}, {"o4", "openai"},
	{"claude-", "anthropic"},
	{"grok-", "xai"},
	{"gemini-", "google"}, {"gemma-", "google"},
	{"glm-", "zai"},
	{"kimi-", "moonshotai"},
	{"qwen", "alibaba"}, {"qwq-", "alibaba"}, {"qvq-", "alibaba"},
	{"deepseek-", "deepseek"},
	{"mistral-", "mistral"}, {"codestral-", "mistral"}, {"devstral-", "mistral"}, {"magistral-", "mistral"},
}

var nativeProviders = set(
	"openai", "anthropic", "google", "xai", "deepseek", "zai", "z-ai", "zhipuai",
	"moonshotai", "alibaba", "meta", "meta-llama", "mistral", "cohere",
)

var trustedProviders = set(
	"google-vertex", "google-vertex-anthropic", "amazon-bedrock", "azure",
	"vercel", "openrouter", "requesty", "fireworks-ai", "togetherai", "deepinfra",
)

func set(names ...string) map[string]bool {
	out := make(map[string]bool, len(names))
	for _, name := range names {
		out[name] = true
	}
	return out
}

const ownerRank = 1000

// providerRank puts the vendor that makes a model before every other seller, so a reseller's
// discount never replaces the list price.
func providerRank(provider, key string) int {
	for _, f := range familyOwners {
		if strings.HasPrefix(key, f.prefix) {
			if f.owner == provider {
				return ownerRank
			}
			break
		}
	}
	switch {
	case nativeProviders[provider]:
		return 100
	case trustedProviders[provider]:
		return 50
	}
	return 10
}

// offer says whose price a feed entry is, to choose between sellers whatever order they come in.
type offer struct {
	rank            int
	provider, model string
}

func (o offer) beats(other offer) bool {
	if o.rank != other.rank {
		return o.rank > other.rank
	}
	if o.provider != other.provider {
		return o.provider < other.provider
	}
	return o.model < other.model
}

// parseFeed reads the price list one model at a time and keeps only the prices.
func parseFeed(r io.Reader) (map[string]Rate, error) {
	limited := &io.LimitedReader{R: r, N: maxFeedBytes}
	dec := json.NewDecoder(limited)
	rates, offers := map[string]Rate{}, map[string]offer{}
	err := eachMember(dec, func(provider string) error {
		return eachMember(dec, func(field string) error {
			if field != "models" {
				return skip(dec)
			}
			return eachMember(dec, func(model string) error {
				var entry json.RawMessage
				if err := dec.Decode(&entry); err != nil {
					return err
				}
				var parsed struct {
					Cost map[string]any `json:"cost"`
				}
				if json.Unmarshal(entry, &parsed) != nil {
					return nil // one odd entry does not spoil the list
				}
				addOffer(rates, offers, provider, model, parsed.Cost)
				return nil
			})
		})
	})
	if err != nil {
		if limited.N <= 0 {
			return nil, fmt.Errorf("the price list is larger than %d MB", maxFeedBytes>>20)
		}
		return nil, fmt.Errorf("read the price list: %w", err)
	}
	if len(rates) == 0 {
		return nil, errors.New("the price list holds no prices")
	}
	return rates, nil
}

// eachMember calls read with every name of the object that comes next. read consumes the value.
// Any other value is skipped.
func eachMember(dec *json.Decoder, read func(name string) error) error {
	token, err := dec.Token()
	if err != nil {
		return err
	}
	if open, ok := token.(json.Delim); !ok || open != '{' {
		if ok { // an array
			for dec.More() {
				if err = skip(dec); err != nil {
					return err
				}
			}
			_, err = dec.Token()
		}
		return err
	}
	for dec.More() {
		name, errName := dec.Token()
		if errName != nil {
			return errName
		}
		text, _ := name.(string)
		if err = read(text); err != nil {
			return err
		}
	}
	_, err = dec.Token()
	return err
}

func skip(dec *json.Decoder) error {
	var ignored json.RawMessage
	return dec.Decode(&ignored)
}

func addOffer(rates map[string]Rate, offers map[string]offer, provider, model string, cost map[string]any) {
	input, okIn := number(cost["input"])
	output, okOut := number(cost["output"])
	key := priceKey(model)
	if !okIn || !okOut || key == "" {
		return
	}
	next := offer{rank: providerRank(provider, key), provider: provider, model: model}
	// A reseller's or coding plan's $0 is not a price. The vendor's own $0 is.
	if input <= 0 && output <= 0 && next.rank < ownerRank {
		return
	}
	if current, taken := offers[key]; taken && !next.beats(current) {
		return
	}
	claude := isClaude(key)
	rate := Rate{Input: input, Output: output, CacheRead: input * 0.1, CacheWrite: positive(cost["cache_write"])}
	if read, ok := number(cost["cache_read"]); ok {
		rate.CacheRead = read
	}
	if claude {
		if rate.CacheWrite == nil {
			rate.CacheWrite = price(input * 1.25)
		}
		rate.CacheWrite1h = price(input * 2) // the feed leaves it out
	}
	rate.Tiers = parseTiers(cost, key, rate, claude)
	rates[key], offers[key] = rate, next
}

func parseTiers(cost map[string]any, key string, base Rate, claude bool) []Tier {
	type entry struct {
		above int64
		cost  map[string]any
	}
	var entries []entry
	if list, ok := cost["tiers"].([]any); ok {
		for _, item := range list {
			tier, _ := item.(map[string]any)
			spec, _ := tier["tier"].(map[string]any)
			size, okSize := number(spec["size"])
			if spec["type"] != "context" || !okSize || size <= 0 {
				continue
			}
			above := int64(size)
			if above%1000 == 1 { // "from 200,001 tokens" is "above 200,000"
				above--
			}
			entries = append(entries, entry{above, tier})
		}
	} else if over, ok := cost["context_over_200k"].(map[string]any); ok {
		above := int64(200_000)
		if spec, known := staticLongContext(key); known {
			above = spec.above
		}
		entries = append(entries, entry{above, over})
	}

	var tiers []Tier
	seen := map[int64]bool{}
	for _, e := range entries {
		input, okIn := number(e.cost["input"])
		output, okOut := number(e.cost["output"])
		if seen[e.above] {
			continue
		}
		seen[e.above] = true
		if !okIn || !okOut {
			continue
		}
		ratio := 1.0
		if base.Input > 0 {
			ratio = input / base.Input
		}
		tier := Tier{Above: e.above, Input: input, Output: output, CacheRead: base.CacheRead * ratio, CacheWrite: positive(e.cost["cache_write"])}
		if read, ok := number(e.cost["cache_read"]); ok {
			tier.CacheRead = read
		}
		if claude {
			if tier.CacheWrite == nil {
				tier.CacheWrite = price(input * 1.25)
			}
			tier.CacheWrite1h = price(input * 2)
		}
		tiers = append(tiers, tier)
	}
	sortTiers(tiers)
	return tiers
}

func isClaude(key string) bool {
	for _, part := range []string{"claude", "opus", "sonnet", "haiku", "fable", "mythos"} {
		if strings.Contains(key, part) {
			return true
		}
	}
	return false
}

func number(value any) (float64, bool) {
	switch v := value.(type) {
	case float64:
		return v, true
	case string:
		f, err := strconv.ParseFloat(v, 64)
		return f, err == nil
	}
	return 0, false
}

func positive(value any) *float64 {
	if v, ok := number(value); ok && v > 0 {
		return price(v)
	}
	return nil
}
