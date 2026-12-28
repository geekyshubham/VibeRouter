package pricing

import (
	"regexp"
	"time"
)

// period is a price that ends, or has ended.
type period struct {
	until time.Time
	rate  Rate
}

// datedPrice is what a vendor charged before the built-in price, which the feed cannot tell: it
// holds one price for each model.
type datedPrice struct {
	earlier []period // the oldest first
	// ignoresFeed is for an id the feed only has old or wrong resellers' prices for.
	ignoresFeed bool
}

func until(end int64, input, output, cacheRead float64) period {
	return period{time.Unix(end, 0), openAI(input, output, cacheRead)}
}

func (p period) doublesAbove200k() period {
	p.rate = p.rate.withLongContext(longContext{200_000, 2, 2, 1.5})
	return p
}

var (
	// "$0.75 through December 31, 2026. $1.50 starting January 1, 2027." The page names no time
	// zone, so midnight is Pacific time, as for Google's daily limits.
	untilNewYear = until(1_798_790_400, 0.75, 3.75, 0.075)
	// Since noon Pacific time on May 15, 2026, these ids are billed "at grok-4.3 pricing".
	oldGrokFast = datedPrice{earlier: []period{until(1_778_871_600, 0.2, 0.5, 0.05)}, ignoresFeed: true}
)

// The sources are named beside datedPrices in TokenPricingCatalog.swift.
var datedPrices = map[string]datedPrice{
	"gemini-3-8-flash": {earlier: []period{untilNewYear}},
	"gemini-3-7-flash": {earlier: []period{untilNewYear}},
	"gemini-3-6-flash": {earlier: []period{untilNewYear}},
	// Since December 1, 2026, Gemini 3.8 Flash answers for it "at Gemini 3.8 Flash rates".
	"gemini-2-5-pro":              {earlier: []period{until(1_796_112_000, 1.25, 10, 0.125).doublesAbove200k(), untilNewYear}},
	"grok-4-1-fast":               oldGrokFast,
	"grok-4-1-fast-reasoning":     oldGrokFast,
	"grok-4-1-fast-non-reasoning": oldGrokFast,
	"grok-4-fast":                 oldGrokFast,
	"grok-4-fast-reasoning":       oldGrokFast,
	"grok-4-fast-non-reasoning":   oldGrokFast,
	"gpt-image-2":                 {ignoresFeed: true},
}

// imageModel matches models that answer with images, whose tokens cost many times more than text.
var imageModel = regexp.MustCompile(`gemini.*-(image|nano-banana)(-|$)`)

// imageOutputPrices are USD per 1M image tokens, from aistudio.google.com/docs/pricing, 2026-12-28.
// Neither the feed nor the Mac app has them.
var imageOutputPrices = map[string]float64{
	"gemini-2-5-flash-image":      30,
	"gemini-3-1-flash-image":      60,
	"gemini-3-1-flash-lite-image": 30,
	"gemini-3-pro-image":          120,
	"gemini-nano-banana-3":        30,
	"gemini-nano-banana-2-1":      30,
}

func imageOutputPrice(key string) *float64 {
	for _, k := range lookupKeys(key) {
		if v, ok := imageOutputPrices[k]; ok {
			return price(v)
		}
	}
	return nil
}
