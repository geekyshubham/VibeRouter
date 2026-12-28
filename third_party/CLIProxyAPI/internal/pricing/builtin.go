package pricing

import "regexp"

// BuiltinCheckedOn is the day the built-in prices were last compared with the vendors' pages.
const BuiltinCheckedOn = "2026-12-28"

func anthropic(input, output, cacheRead float64) Rate {
	return Rate{Input: input, Output: output, CacheRead: cacheRead, CacheWrite: price(input * 1.25), CacheWrite1h: price(input * 2)}
}

func openAI(input, output, cached float64) Rate {
	return Rate{Input: input, Output: output, CacheRead: cached}
}

// openAIWrites is for models that bill cache writes.
func openAIWrites(input, output, cached float64) Rate {
	return Rate{Input: input, Output: output, CacheRead: cached, CacheWrite: price(input * 1.25)}
}

// Exact ids: a model that is not listed is unpriced, whatever its name resembles.
var openAIRates = map[string]Rate{
	"gpt-6-3-astra":       openAIWrites(8, 40, 0.4),
	"gpt-6-2-astra":       openAIWrites(8, 40, 0.4),
	"gpt-6-2-sol":         openAIWrites(2, 10, 0.1),
	"gpt-6-2-cyber":       openAIWrites(40, 200, 2),
	"gpt-6-1-sol":         openAIWrites(2, 10, 0.1),
	"gpt-6-1-terra":       openAIWrites(1, 5, 0.05),
	"gpt-6-astra":         openAIWrites(10, 50, 1),
	"gpt-6-sol":           openAIWrites(2, 10, 0.2),
	"gpt-6-luna":          openAIWrites(0.1, 0.5, 0.01),
	"gpt-6-cyber":         openAIWrites(20, 100, 2),
	"gpt-5-6-sol":         openAIWrites(5, 30, 0.5),
	"gpt-5-6":             openAIWrites(5, 30, 0.5), // the bare id is Sol
	"gpt-5-6-terra":       openAIWrites(2, 12, 0.2),
	"gpt-5-6-luna":        openAIWrites(0.2, 1.2, 0.02),
	"gpt-5-6-cyber":       openAIWrites(12.5, 75, 1.25),
	"gpt-5-5":             openAI(5, 30, 0.5),
	"gpt-5-5-pro":         openAI(30, 180, 0),
	"gpt-5-5-cyber":       openAI(12.5, 75, 1.25),
	"chat-latest":         openAI(5, 30, 0.5),
	"codex-auto-review":   openAI(5, 30, 0.5),
	"gpt-5-4":             openAI(2.5, 15, 0.25),
	"gpt-5-4-pro":         openAI(30, 180, 0),
	"gpt-5-4-mini":        openAI(0.75, 4.5, 0.075),
	"gpt-5-4-nano":        openAI(0.2, 1.25, 0.02),
	"gpt-5-3-codex":       openAI(1.75, 14, 0.175),
	"gpt-5-3-codex-spark": openAI(0, 0, 0),
	"gpt-5-2":             openAI(1.75, 14, 0.175),
	"gpt-5-2-codex":       openAI(1.75, 14, 0.175),
	"gpt-5-2-pro":         openAI(21, 168, 0),
	"gpt-5-1":             openAI(1.25, 10, 0.125),
	"gpt-5-1-codex":       openAI(1.25, 10, 0.125),
	"gpt-5-1-codex-mini":  openAI(0.25, 2, 0.025),
	"gpt-5":               openAI(1.25, 10, 0.125),
	"gpt-5-codex":         openAI(1.25, 10, 0.125),
	"gpt-5-codex-mini":    openAI(0.25, 2, 0.025),
	"gpt-5-search-api":    openAI(1.25, 10, 0.125),
	"gpt-5-pro":           openAI(15, 120, 0),
	"gpt-5-mini":          openAI(0.25, 2, 0.025),
	"gpt-5-nano":          openAI(0.05, 0.4, 0.005),
	"gpt-4-1":             openAI(2, 8, 0.5),
	"gpt-4-1-mini":        openAI(0.4, 1.6, 0.1),
	"gpt-4o":              openAI(2.5, 10, 1.25),
	"gpt-4o-mini":         openAI(0.15, 0.6, 0.075),
	"o3":                  openAI(2, 8, 0.5),
	"gpt-image-2":         openAI(5, 30, 1.25), // text prompt, image answer; pictures in the prompt cost 8
	"o1":                  openAI(15, 60, 7.5),
}

var claudeRates = map[string]Rate{
	"claude-fable-5-2":      anthropic(8, 40, 0.2),
	"claude-mythos-5-2":     anthropic(8, 40, 0.2),
	"claude-fable-5-1":      anthropic(10, 50, 0.25),
	"claude-mythos-5-1":     anthropic(10, 50, 0.25),
	"claude-fable-5":        anthropic(10, 50, 1),
	"claude-mythos-5":       anthropic(10, 50, 1),
	"claude-mythos-preview": anthropic(10, 50, 1),
	"claude-opus-5-6":       anthropic(4, 20, 0.2),
	"claude-opus-5-5":       anthropic(4, 20, 0.2),
	"claude-opus-5":         anthropic(5, 25, 0.5),
	"claude-opus-4-8":       anthropic(5, 25, 0.5),
	"claude-opus-4-7":       anthropic(5, 25, 0.5),
	"claude-opus-4-6":       anthropic(5, 25, 0.5),
	"claude-opus-4-5":       anthropic(5, 25, 0.5),
	"claude-opus-4-1":       anthropic(15, 75, 1.5),
	"claude-opus-4":         anthropic(15, 75, 1.5),
	"claude-opus-3":         anthropic(15, 75, 1.5),
	"claude-sonnet-5-6":     anthropic(2, 10, 0.1),
	"claude-sonnet-5-5":     anthropic(2, 10, 0.1),
	"claude-sonnet-5":       anthropic(2, 10, 0.2),
	"claude-sonnet-4-6":     anthropic(3, 15, 0.3),
	"claude-sonnet-4-5":     anthropic(3, 15, 0.3),
	"claude-sonnet-4":       anthropic(3, 15, 0.3),
	"claude-sonnet-3-7":     anthropic(3, 15, 0.3),
	"claude-sonnet-3-5":     anthropic(3, 15, 0.3),
	"claude-haiku-5-5":      anthropic(0.1, 0.5, 0.01), // prompts over 100k: see staticLongContext
	"claude-haiku-4-5":      anthropic(1, 5, 0.1),
	"claude-haiku-3-5":      anthropic(0.8, 4, 0.08),
}

// A rule prices the ids that match when. A nil rate means the vendor's price is not known.
type rule struct {
	when string
	rate *Rate
	re   *regexp.Regexp
}

// A family is the rules for one vendor, the most specific first. An id that belongs to a family
// and matches none of its rules is unpriced.
type family struct {
	when  string
	rules []rule
	re    *regexp.Regexp
}

func at(input, output, cacheRead float64) *Rate {
	return &Rate{Input: input, Output: output, CacheRead: cacheRead}
}

func atWrites(input, output, cacheRead, cacheWrite float64) *Rate {
	return &Rate{Input: input, Output: output, CacheRead: cacheRead, CacheWrite: price(cacheWrite)}
}

// Cursor is looked up before OpenAI and Anthropic, so "cursor-auto" never reaches a wider rule.
var cursorFamily = compile([]family{{when: ``, rules: []rule{
	{when: `^cursor-auto`, rate: atWrites(1.25, 6, 0.25, 1.25)},
	{when: `^composer|-composer`, rate: at(0.5, 2.5, 0.05)},
}}})[0]

var families = compile([]family{
	{when: `gemini`, rules: []rule{
		{when: `3-8-flash-cyber`, rate: at(1.5, 7.5, 0.15)},
		{when: `3-5-flash-lite`, rate: at(0.3, 2.5, 0.03)},
		{when: `3-5-flash`, rate: at(1.5, 9, 0.15)},
		{when: `gemini-3-[678]-flash`, rate: at(1.5, 7.5, 0.15)}, // half until 2027: see datedPrices
		{when: `3-1-flash-lite`, rate: at(0.25, 1.5, 0.025)},
		{when: `3-1-flash|gemini-3-flash`, rate: at(0.5, 3, 0.05)},
		{when: `2-5-flash-lite`, rate: at(0.1, 0.4, 0.01)},
		{when: `2-5-flash`, rate: at(0.3, 2.5, 0.03)},
		{when: `2-0-flash`, rate: at(0.1, 0.4, 0.025)},
		{when: `gemini-3(-1)?-pro`, rate: at(2, 12, 0.2)},
		{when: `2-5-pro`, rate: at(1.5, 7.5, 0.15)}, // now Gemini 3.8 Flash: see datedPrices
	}},
	{when: `grok`, rules: []rule{
		{when: `grok-build|grok-4-[67]-build|grok-code`, rate: at(1, 2, 0.2)},
		{when: `grok-4(-1)?-fast`, rate: at(1.25, 2.5, 0.2)}, // now Grok 4.3: see datedPrices
		{when: `grok-4-20|grok-4-3`, rate: at(1.25, 2.5, 0.2)},
		{when: `grok-4-5`, rate: at(2, 6, 0.3)},
		{when: `grok-4-[67](-|$)`, rate: at(2, 6, 0.5)},
	}},
	{when: `deepseek-v4`, rules: []rule{
		{when: `flash`, rate: at(0.15, 0.6, 0.003)},
		{when: `deepseek-v4-pro`, rate: at(0.435, 0.87, 0.003625)},
	}},
	{when: `qwen3-8-max`, rules: []rule{
		{when: ``, rate: atWrites(2, 6, 0.25, 2.5)},
	}},
	{when: `muse-spark`, rules: []rule{
		{when: `-contributor$`, rate: at(0.1, 0.2, 0.002)},
		{when: ``, rate: at(1.25, 4.25, 0.15)},
	}},
	{when: `kimi|moonshot`, rules: []rule{
		{when: `kimi-k3-1-pro-highspeed`, rate: at(4, 20, 0.2)},
		{when: `kimi-k3-1-pro`, rate: at(2, 10, 0.2)},
		{when: `kimi-k3-2-flash`, rate: at(0.3, 1.2, 0.006)},
		{when: `kimi-k3`, rate: at(3, 15, 0.3)},
		{when: `kimi-k2-7-code-highspeed`, rate: at(1.9, 8, 0.38)},
		{when: `kimi-k2-7`, rate: at(0.95, 4, 0.19)},
		{when: `kimi-k2-5`, rate: at(0.6, 3, 0.1)},
		{when: `kimi-k2-6`, rate: at(0.95, 4, 0.16)},
	}},
	{when: `glm-5`, rules: []rule{
		{when: `flashx`, rate: at(0.37, 1.25, 0.075)},
		{when: `flash`, rate: at(0.15, 0.5, 0.03)},
		{when: `glm-5-[123]`, rate: at(1.4, 4.4, 0.26)},
		{when: `glm-5-\d`},
		{when: ``, rate: at(1, 3.2, 0.2)},
	}},
})

func compile(list []family) []family {
	for i := range list {
		list[i].re = regexp.MustCompile(list[i].when)
		for j := range list[i].rules {
			list[i].rules[j].re = regexp.MustCompile(list[i].rules[j].when)
		}
	}
	return list
}

func (f family) lookUp(key string) (Rate, bool) {
	for _, r := range f.rules {
		if r.re.MatchString(key) {
			if r.rate == nil {
				return Rate{}, false
			}
			return *r.rate, true
		}
	}
	return Rate{}, false
}

func builtinBase(key string) (Rate, bool) {
	if rate, ok := cursorFamily.lookUp(key); ok {
		return rate, true
	}
	if model, ok := openAIKey(key); ok {
		rate, known := openAIRates[model]
		return rate, known
	}
	if model, ok := claudeKey(key); ok {
		rate, known := claudeRates[model]
		return rate, known
	}
	for _, f := range families {
		if f.re.MatchString(key) {
			return f.lookUp(key)
		}
	}
	return Rate{}, false
}

type longContext struct {
	above                int64
	input, cache, output float64
}

var (
	openAILong       = regexp.MustCompile(`gpt-(5-[456]|6)(-|$)`)
	openAIShortSmall = regexp.MustCompile(`gpt-5-4-(mini|nano)`)
	openAIShortCyber = regexp.MustCompile(`gpt-5-[56]-cyber`)
	geminiLong       = regexp.MustCompile(`gemini-3(-\d+)?-pro`)
	grokShort        = regexp.MustCompile(`composer|mini`)
	grokLong         = regexp.MustCompile(`grok-4|grok-code`)
)

// staticLongContext is the long-prompt step the built-in table assumes for a model.
func staticLongContext(key string) (longContext, bool) {
	if model, _ := claudeKey(key); model == "claude-haiku-5-5" {
		return longContext{100_000, 5, 5, 5}, true
	}
	if openAILong.MatchString(key) && !openAIShortSmall.MatchString(key) && !openAIShortCyber.MatchString(key) ||
		contains(key, "codex-auto-review") {
		return longContext{272_000, 2, 2, 1.5}, true
	}
	if geminiLong.MatchString(key) && !imageModel.MatchString(key) {
		return longContext{200_000, 2, 2, 1.5}, true
	}
	if contains(key, "grok") && !grokShort.MatchString(key) && (grokLong.MatchString(key) || hasWord(key, "build")) {
		return longContext{200_000, 2, 2, 2}, true
	}
	return longContext{}, false
}

func withStaticLongContext(rate Rate, key string) Rate {
	if spec, ok := staticLongContext(key); ok {
		return rate.withLongContext(spec)
	}
	return rate
}

// builtinRate is the built-in table only, without the feed.
func builtinRate(key string) (Rate, bool) {
	if hasWord(key, "free") {
		return freeRate, true
	}
	rate, ok := builtinBase(key)
	if !ok {
		return Rate{}, false
	}
	return surcharged(withStaticLongContext(rate, key), key), true
}

var freeRate = Rate{CacheWrite: price(0), CacheWrite1h: price(0)}
