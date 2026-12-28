// Package pricing turns token counts into US dollars at public list prices. It is a port of the
// Mac app's TokenPricingCatalog.swift and RemotePricingCatalog.swift, and a test compares the two,
// so the console and the app show the same cost for the same request.
package pricing

import "sort"

const perMTok = 1_000_000

// Rate is a model's list price in USD per 1M tokens.
type Rate struct {
	Input     float64
	Output    float64
	CacheRead float64
	// CacheWrite is the 5-minute write price. Nil: writes cost the same as input.
	CacheWrite *float64
	// CacheWrite1h is nil when the vendor does not sell 1-hour writes.
	CacheWrite1h *float64
	// ImageOutput is the price of image tokens in the output. Nil: not known, or no images.
	ImageOutput *float64
	// Tiers are the prices for long prompts, smallest threshold first.
	Tiers []Tier
}

// Tier is the price of a whole request whose prompt is larger than Above tokens.
type Tier struct {
	Above        int64
	Input        float64
	Output       float64
	CacheRead    float64
	CacheWrite   *float64
	CacheWrite1h *float64
}

// Tokens are the counts of one request. The parts do not overlap.
type Tokens struct {
	Input        int64 // without anything read from or written to the cache
	CacheRead    int64
	CacheWrite   int64 // 5-minute writes, or writes of an unknown lifetime
	CacheWrite1h int64
	Output       int64 // text, with reasoning
	ImageOutput  int64
	// UnknownOutput may be text or images: the provider did not say.
	UnknownOutput int64
}

// Total is every token of the request.
func (t Tokens) Total() int64 { return t.prompt() + t.Output + t.ImageOutput + t.UnknownOutput }

func (t Tokens) prompt() int64 { return t.Input + t.CacheRead + t.CacheWrite + t.CacheWrite1h }

func price(v float64) *float64 { return &v }

func times(v *float64, factor float64) *float64 {
	if v == nil {
		return nil
	}
	return price(*v * factor)
}

func (r Rate) scaled(factor float64) Rate {
	if factor == 1 {
		return r
	}
	tiers := make([]Tier, len(r.Tiers))
	for i, t := range r.Tiers {
		tiers[i] = Tier{
			Above: t.Above, Input: t.Input * factor, Output: t.Output * factor, CacheRead: t.CacheRead * factor,
			CacheWrite: times(t.CacheWrite, factor), CacheWrite1h: times(t.CacheWrite1h, factor),
		}
	}
	return Rate{
		Input: r.Input * factor, Output: r.Output * factor, CacheRead: r.CacheRead * factor,
		CacheWrite: times(r.CacheWrite, factor), CacheWrite1h: times(r.CacheWrite1h, factor),
		ImageOutput: times(r.ImageOutput, factor), Tiers: tiers,
	}
}

func (r Rate) withLongContext(spec longContext) Rate {
	r.Tiers = []Tier{{
		Above: spec.above, Input: r.Input * spec.input, Output: r.Output * spec.output, CacheRead: r.CacheRead * spec.cache,
		CacheWrite: times(r.CacheWrite, spec.cache), CacheWrite1h: times(r.CacheWrite1h, spec.cache),
	}}
	return r
}

func sortTiers(tiers []Tier) {
	sort.SliceStable(tiers, func(i, j int) bool { return tiers[i].Above < tiers[j].Above })
}

// forPrompt is the rate of one request with a prompt of this size.
func (r Rate) forPrompt(prompt int64) Rate {
	for i := len(r.Tiers) - 1; i >= 0; i-- {
		t := r.Tiers[i]
		if prompt <= t.Above {
			continue
		}
		ratio := 1.0
		if r.Input > 0 {
			ratio = t.Input / r.Input
		}
		out := Rate{Input: t.Input, Output: t.Output, CacheRead: t.CacheRead, CacheWrite: t.CacheWrite, CacheWrite1h: t.CacheWrite1h, ImageOutput: r.ImageOutput}
		if out.CacheWrite == nil {
			out.CacheWrite = times(r.CacheWrite, ratio)
		}
		if out.CacheWrite1h == nil {
			out.CacheWrite1h = times(r.CacheWrite1h, ratio)
		}
		return out
	}
	return r
}

// cost is the price of one request, before any speed or batch factor, and how many of its tokens
// have no known price and are not in it.
func (r Rate) cost(t Tokens) (usd float64, unpriced int64) {
	e := r.forPrompt(t.prompt())
	write := e.Input
	if e.CacheWrite != nil {
		write = *e.CacheWrite
	}
	write1h := write
	if e.CacheWrite1h != nil {
		write1h = *e.CacheWrite1h
	}
	image := 0.0
	unpriced = t.UnknownOutput
	if e.ImageOutput != nil {
		image = *e.ImageOutput
	} else {
		unpriced += t.ImageOutput
	}
	return (float64(t.Input)*e.Input + float64(t.Output)*e.Output + float64(t.CacheRead)*e.CacheRead +
		float64(t.CacheWrite)*write + float64(t.CacheWrite1h)*write1h + float64(t.ImageOutput)*image) / perMTok, unpriced
}
