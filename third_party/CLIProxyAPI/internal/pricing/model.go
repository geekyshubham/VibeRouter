package pricing

import (
	"regexp"
	"strings"
	"time"
)

var (
	bedrockVersion = regexp.MustCompile(`-v\d+:\d+$`)
	dateSuffix     = regexp.MustCompile(`-\d{8}$`)
	labelSuffix    = regexp.MustCompile(` \([^)]*\)$`)
	contextSuffix  = regexp.MustCompile(`\[[^\]]*\]$`)
	openAIModel    = regexp.MustCompile(`^(cursor-)?(gpt-|codex|chatgpt-|chat-latest|o\d)`)
	dashedDate     = regexp.MustCompile(`-20\d\d-\d\d-\d\d$`)
	noFastMode     = regexp.MustCompile(`-(pro|nano|cyber)(-|$)`)

	variantSuffixes = []*regexp.Regexp{
		regexp.MustCompile(`-exp(-[a-z0-9]+)*$`),
		regexp.MustCompile(`-preview(-[a-z0-9]+)*$`),
		regexp.MustCompile(`-thinking$`),
		regexp.MustCompile(`-fast$`),
		regexp.MustCompile(`-(high|low|medium|xhigh|minimal)$`),
		regexp.MustCompile(`-max$`),
	}
)

func contains(key, part string) bool { return strings.Contains(key, part) }

func words(key string) []string {
	return strings.FieldsFunc(key, func(r rune) bool { return r == '-' })
}

func hasWord(key, word string) bool {
	for _, w := range words(key) {
		if w == word {
			return true
		}
	}
	return false
}

// normalize strips provider prefixes, dates and versions from a model id.
func normalize(raw string) string {
	name := strings.TrimSpace(raw)
	if strings.HasPrefix(name, "[") {
		if end := strings.Index(name, "]"); end >= 0 {
			name = strings.TrimSpace(name[end+1:])
		}
	}
	name = strings.TrimPrefix(name, "anthropic.")
	if slash := strings.LastIndex(name, "/"); slash >= 0 {
		name = name[slash+1:]
	}
	if dot := strings.LastIndex(name, "."); dot >= 0 && strings.HasPrefix(name[dot+1:], "claude-") {
		name = name[dot+1:]
	}
	name = bedrockVersion.ReplaceAllString(name, "")
	if base := dateSuffix.ReplaceAllString(name, ""); base != "" {
		name = base
	}
	return name
}

// priceKey is the lower-case, dashed id prices are kept under: "openai/GPT-5.4" is "gpt-5-4".
func priceKey(raw string) string {
	name := strings.ToLower(normalize(labelSuffix.ReplaceAllString(raw, "")))
	return strings.ReplaceAll(contextSuffix.ReplaceAllString(name, ""), ".", "-")
}

func withoutVariant(key string) (string, bool) {
	for _, pattern := range variantSuffixes {
		if at := pattern.FindStringIndex(key); at != nil && at[0] > 0 {
			return key[:at[0]], true
		}
	}
	return "", false
}

// lookupKeys are the key itself, then the key with variant endings taken off one by one:
// "gpt-5-6-luna-max", "gpt-5-6-luna".
func lookupKeys(key string) []string {
	keys := []string{key}
	for {
		next, ok := withoutVariant(key)
		if !ok || !strings.Contains(next, "-") {
			return keys
		}
		keys = append(keys, next)
		key = next
	}
}

// openAIKey is OpenAI's own id behind a variant name. False for other vendors.
func openAIKey(key string) (string, bool) {
	if !openAIModel.MatchString(key) {
		return "", false
	}
	undated := dashedDate.ReplaceAllString(strings.TrimPrefix(key, "cursor-"), "")
	for _, k := range lookupKeys(undated) {
		if _, ok := openAIRates[k]; ok {
			return k, true
		}
	}
	return undated, true
}

var (
	claudeFamilies = map[string]bool{"opus": true, "sonnet": true, "haiku": true, "fable": true, "mythos": true}
	claudeVariants = map[string]bool{
		"claude": true, "thinking": true, "fast": true, "high": true, "low": true, "medium": true,
		"xhigh": true, "minimal": true, "max": true, "latest": true, "v1": true, "1m": true,
	}
)

// claudeKey is Anthropic's id behind any order or variant tools use: "claude-4-6-opus-high" is
// "claude-opus-4-6". False for other vendors. A word nobody recognises stays in the key, so a new
// model never passes for an old one.
func claudeKey(key string) (string, bool) {
	list := words(key)
	if len(list) > 0 && (list[0] == "cursor" || list[0] == "gemini") { // reseller prefixes
		list = list[1:]
	}
	if len(list) == 0 || list[0] != "claude" && !claudeFamilies[list[0]] {
		return "", false
	}
	name := ""
	for _, w := range list {
		if claudeFamilies[w] {
			name = w
			break
		}
	}
	if name == "" {
		return "", false
	}
	out := []string{"claude", name}
	for _, w := range list {
		if w != name && !claudeVariants[w] {
			out = append(out, w)
		}
	}
	return strings.Join(out, "-"), true
}

// Speed is a processing speed a vendor sells at a higher price.
type Speed uint8

const (
	Standard Speed = iota
	Fast
	Ultrafast
)

// Billing is how a request was billed, beyond its model and token counts.
type Billing struct {
	Speed     Speed
	HalfPrice bool // batch and flex processing
}

// OpenAIBilling reads an OpenAI service tier. OpenAI renamed "priority" to "fast".
func OpenAIBilling(tier string) Billing {
	switch strings.ToLower(tier) {
	case "fast", "priority":
		return Billing{Speed: Fast}
	case "ultrafast":
		return Billing{Speed: Ultrafast}
	case "flex", "batch":
		return Billing{HalfPrice: true}
	}
	return Billing{}
}

// ClaudeBilling reads the speed in a Claude usage object.
func ClaudeBilling(speed string) Billing {
	if strings.EqualFold(speed, "fast") {
		return Billing{Speed: Fast}
	}
	return Billing{}
}

var fastClaudeModels = map[string]bool{
	"claude-fable-5-2": true, "claude-mythos-5-2": true, "claude-opus-5-6": true, "claude-opus-5-5": true, "claude-opus-5": true,
}

// Ultrafast on GPT-6.2 costs 3x until this moment (midnight, Pacific time) and 6x after it.
var ultrafastPromotionEnd = time.Unix(1_803_888_000, 0)

// speedFactor is 1 for a model the vendor does not sell at that speed.
func speedFactor(speed Speed, key string, at time.Time) float64 {
	switch speed {
	case Fast:
		if model, ok := claudeKey(key); ok {
			if fastClaudeModels[model] {
				return 2
			}
			return 1
		}
		model, ok := openAIKey(key)
		switch {
		case !ok || noFastMode.MatchString(model):
			return 1
		case model == "gpt-5-5":
			return 2.5
		case strings.HasPrefix(model, "gpt-4-1"):
			return 1.75
		case strings.HasPrefix(model, "gpt-4o"):
			return 1.7
		}
		return 2
	case Ultrafast:
		switch model, _ := openAIKey(key); model {
		case "gpt-6-2-astra", "gpt-6-2-sol":
			if at.Before(ultrafastPromotionEnd) {
				return 3
			}
			return 6
		case "gpt-6-astra", "gpt-6-1-sol":
			return 6
		}
	}
	return 1
}

// surcharged adds the fast-mode price to a model whose name asks for it ("gpt-6-sol-fast").
func surcharged(rate Rate, key string) Rate {
	if !hasWord(key, "fast") {
		return rate
	}
	return rate.scaled(speedFactor(Fast, key, time.Time{}))
}

func (b Billing) factor(key string, at time.Time) float64 {
	factor := 1.0
	if !hasWord(key, "fast") { // a name that says "fast" carries the surcharge in its rate
		factor = speedFactor(b.Speed, key, at)
	}
	if b.HalfPrice {
		factor /= 2
	}
	return factor
}
