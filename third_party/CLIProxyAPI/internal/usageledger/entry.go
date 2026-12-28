package usageledger

import (
	"regexp"
	"strings"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/pricing"
	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
)

// Tokens are counts that do not overlap.
type Tokens struct {
	Input      int64 // new input, without anything read from or written to the cache
	CacheRead  int64
	CacheWrite int64
	Output     int64 // with reasoning
}

// Total is every token of the request.
func (t Tokens) Total() int64 { return t.Input + t.CacheRead + t.CacheWrite + t.Output }

// Entry is one attempt at a provider. It never holds a prompt, a reply, an error text, a header
// or an API key.
type Entry struct {
	ID             int64
	At             time.Time // when the attempt ended
	Provider       string
	Model          string
	RequestedModel string
	Account        string // the account's file name
	Label          string
	OK             bool
	Status         int  // 0 when the provider did not answer
	LimitNamed     bool // a refusal with 429 that says a usage limit is reached; kept in memory only
	Latency        time.Duration
	TTFT           time.Duration
	Tokens         Tokens
	CostUSD        float64
	Priced         bool  // the whole cost is known
	Unpriced       int64 // tokens that are not in CostUSD
}

// Reason sorts a failure for the console. It is empty for an answered attempt.
func (e Entry) Reason() string {
	switch {
	case e.OK:
		return ""
	case e.Status == 429 && !e.LimitNamed:
		return "rate_limited"
	case e.Status == 402 || e.Status == 429:
		return "limit"
	case e.Status == 401:
		return "sign_in"
	case e.Status == 404:
		return "not_found"
	case e.Status == 408 || e.Status >= 500:
		return "provider_down"
	case e.Status >= 400:
		return "refused"
	}
	return "other"
}

var limitWords = regexp.MustCompile(`usage.?limit|quota|exhausted your|limit (has been |was )?reached|credit`)

// namesLimit reports whether a refusal says that a usage limit is reached. Providers also answer
// 429 to too many requests at once, and to clients they do not know, while nothing is used up.
func namesLimit(body string) bool {
	text := strings.ToLower(body)
	text = strings.ReplaceAll(text, "(e.g. check quota)", "") // Google adds it to every 429
	return limitWords.MatchString(text)
}

// providerID is the id the console uses for the provider that answered.
func providerID(record usage.Record) string {
	if strings.HasPrefix(strings.ToLower(record.Model), "kiro/") || strings.HasPrefix(strings.ToLower(record.Alias), "kiro/") {
		return "kiro" // the Mac app answers Kiro through a Claude entry
	}
	switch provider := strings.ToLower(strings.TrimSpace(record.Provider)); provider {
	case "gemini-cli":
		return "gemini"
	case "xai":
		return "grok"
	case "":
		return "unknown"
	default:
		return provider
	}
}

// measure turns a provider's own counts into parts that do not overlap. Providers disagree on
// whether input includes the cache and output includes reasoning.
func measure(record usage.Record) (pricing.Tokens, pricing.Billing) {
	d := record.Detail
	switch strings.ToLower(strings.TrimSpace(record.Provider)) {
	case "claude", "kiro":
		writes := max(0, d.CacheCreationTokens)
		oneHour := min(max(0, d.CacheCreation1hTokens), writes)
		return pricing.Tokens{
			Input: max(0, d.InputTokens), CacheRead: max(0, d.CacheReadTokens),
			CacheWrite: writes - oneHour, CacheWrite1h: oneHour, Output: max(0, d.OutputTokens),
		}, pricing.ClaudeBilling(d.Speed)
	case "gemini", "gemini-cli", "vertex", "aistudio", "antigravity":
		cached := min(max(0, d.CachedTokens), max(0, d.InputTokens))
		tokens := pricing.Tokens{Input: max(0, d.InputTokens) - cached, CacheRead: cached, Output: max(0, d.ReasoningTokens)}
		switch answer := max(0, d.OutputTokens); {
		case d.ImageOutputTokens != nil:
			tokens.ImageOutput = min(max(0, *d.ImageOutputTokens), answer)
			tokens.Output += answer - tokens.ImageOutput
		case pricing.SplitsOutput(record.Model):
			tokens.UnknownOutput = answer
		default:
			tokens.Output += answer
		}
		return tokens, pricing.Billing{}
	default:
		input := max(0, d.InputTokens)
		cached := min(max(0, d.CachedTokens), input)
		writes := min(max(0, d.CacheCreationTokens), input-cached)
		return pricing.Tokens{
			Input: input - cached - writes, CacheRead: cached, CacheWrite: writes, Output: max(0, d.OutputTokens),
		}, pricing.OpenAIBilling(record.ServiceTier)
	}
}
