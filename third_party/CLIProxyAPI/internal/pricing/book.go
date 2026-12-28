package pricing

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"time"

	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
)

const (
	SourceName = "models.dev"
	SourceURL  = "https://models.dev"

	refreshAfter = 24 * time.Hour
	checkEvery   = time.Hour
	fetchTimeout = 2 * time.Minute // a Raspberry Pi needs a while to read 7.5 MB
	memoLimit    = 2000
	fileSchema   = 1
)

// ErrUnreachable is what the owner reads when the price list could not be fetched.
var ErrUnreachable = errors.New("The price list could not be reached. The saved prices are still used.") //nolint:staticcheck // shown to people

// Where a price comes from.
const (
	FromFeed    = "feed"
	FromBuiltin = "builtin"
	FromFree    = "free"
)

// Quote is the price of a model at one time.
type Quote struct {
	Rate
	From string
	key  string
}

// Book answers what a model costs. Prices from the feed win over the built-in table, and a model
// neither knows has no price: it is never priced as a relative.
type Book struct {
	path       string
	autoUpdate func() bool
	client     func() *http.Client
	url        string

	fetching sync.Mutex // one download at a time

	mu        sync.RWMutex
	rates     map[string]Rate
	fetchedAt time.Time
	failed    bool
	memo      map[string]prices
}

// prices are what a model cost over time.
type prices struct {
	earlier []pricePeriod // the oldest first
	current *Quote        // after the last of them; nil when nobody knows it
}

type pricePeriod struct {
	until time.Time
	quote Quote
}

func (p prices) at(when time.Time) (Quote, bool) {
	for _, e := range p.earlier {
		if when.Before(e.until) {
			return e.quote, true
		}
	}
	if p.current == nil {
		return Quote{}, false
	}
	return *p.current, true
}

// Open loads the prices saved in dir. autoUpdate says whether Run may fetch, and client makes the
// HTTP client, so a changed proxy setting is used at once.
func Open(dir string, autoUpdate func() bool, client func() *http.Client) *Book {
	b := &Book{path: filepath.Join(dir, "prices.json"), autoUpdate: autoUpdate, client: client, url: feedURL, memo: map[string]prices{}}
	if err := b.load(); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.WithError(err).Warn("the saved prices could not be read; using the built-in prices")
	}
	return b
}

// Find returns the list price of a model at a time, or false when nobody knows it.
func (b *Book) Find(model string, at time.Time) (Quote, bool) {
	b.mu.RLock()
	list, known := b.memo[model]
	b.mu.RUnlock()
	if !known {
		b.mu.Lock()
		if list, known = b.memo[model]; !known {
			list = b.lookUp(model)
			if len(b.memo) >= memoLimit { // clients choose the names, so they are not trusted to be few
				b.memo = map[string]prices{}
			}
			b.memo[model] = list
		}
		b.mu.Unlock()
	}
	return list.at(at)
}

func (b *Book) lookUp(model string) prices {
	if model == "gemini-unknown" || model == "antigravity-unknown" || strings.HasSuffix(model, " (unpriced)") {
		return prices{} // names the Mac app gives to usage whose model it cannot tell
	}
	key := priceKey(model)
	if key == "" {
		return prices{}
	}
	if hasWord(key, "free") {
		return prices{current: &Quote{Rate: freeRate, From: FromFree, key: key}}
	}
	quote := func(rate Rate, from string) *Quote {
		if imageModel.MatchString(key) {
			rate.ImageOutput = imageOutputPrice(key)
		}
		return &Quote{Rate: rate, From: from, key: key}
	}
	builtin := func() *Quote {
		if rate, ok := builtinRate(key); ok {
			return quote(rate, FromBuiltin)
		}
		return nil
	}
	keys := lookupKeys(key)
	if claude, ok := claudeKey(key); ok {
		keys = append(keys, claude)
	}
	for _, k := range keys {
		dated, changes := datedPrices[k]
		rate, fed := b.rates[k]
		if !changes && !fed {
			continue
		}
		var out prices
		for _, p := range dated.earlier {
			out.earlier = append(out.earlier, pricePeriod{p.until, *quote(p.rate, FromBuiltin)})
		}
		if !fed || dated.ignoresFeed {
			out.current = builtin()
			return out
		}
		if len(rate.Tiers) == 0 {
			rate = withStaticLongContext(rate, key)
		}
		if !strings.Contains(k, "fast") {
			rate = surcharged(rate, key)
		}
		out.current = quote(rate, FromFeed)
		return out
	}
	return prices{current: builtin()}
}

// Cost prices one request made at that time. unpriced counts the tokens without a known price,
// which are not in usd. ok is false when the price of the request is not known in full.
func (b *Book) Cost(model string, tokens Tokens, billing Billing, at time.Time) (usd float64, unpriced int64, ok bool) {
	quote, known := b.Find(model, at)
	if !known {
		return 0, tokens.Total(), false
	}
	usd, unpriced = quote.cost(tokens)
	return usd * billing.factor(quote.key, at), unpriced, unpriced == 0
}

// SplitsOutput says whether a model answers with images, so its output needs two prices.
func SplitsOutput(model string) bool { return imageModel.MatchString(priceKey(model)) }

// Status is when the feed was last read, and whether the last try failed.
func (b *Book) Status() (fetchedAt time.Time, failed bool) {
	b.mu.RLock()
	defer b.mu.RUnlock()
	return b.fetchedAt, b.failed
}

// Run fetches the feed once a day until ctx ends, while automatic updates are on.
func (b *Book) Run(ctx context.Context) {
	ticker := time.NewTicker(checkEvery)
	defer ticker.Stop()
	for {
		fetchedAt, _ := b.Status()
		age := time.Since(fetchedAt)
		if b.autoUpdate() && (age >= refreshAfter || age < 0) {
			if err := b.Refresh(ctx); err != nil && ctx.Err() == nil {
				log.WithError(err).Info("the price list could not be updated")
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// Refresh fetches the feed now. The saved prices stay in use when it fails.
func (b *Book) Refresh(ctx context.Context) error {
	b.fetching.Lock()
	defer b.fetching.Unlock()
	rates, err := b.fetch(ctx)
	b.mu.Lock()
	b.failed = err != nil
	if err == nil {
		b.use(rates, time.Now().UTC())
	}
	fetchedAt := b.fetchedAt
	b.mu.Unlock()
	if err != nil {
		return err
	}
	if err = b.save(rates, fetchedAt); err != nil {
		log.WithError(err).Warn("the prices could not be saved; they are used until VibeRouter restarts")
	}
	return nil
}

// use replaces the feed prices. The caller holds mu.
func (b *Book) use(rates map[string]Rate, at time.Time) {
	if !reflect.DeepEqual(b.rates, rates) {
		b.memo = map[string]prices{}
	}
	b.rates, b.fetchedAt = rates, at
}

func (b *Book) fetch(ctx context.Context) (map[string]Rate, error) {
	ctx, cancel := context.WithTimeout(ctx, fetchTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, b.url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	resp, err := b.client().Do(req)
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("the price list answered with status %d", resp.StatusCode)
	}
	return parseFeed(resp.Body)
}

type savedTier struct {
	Above        int64    `json:"above"`
	Input        float64  `json:"in"`
	Output       float64  `json:"out"`
	CacheRead    float64  `json:"cr"`
	CacheWrite   *float64 `json:"cw,omitempty"`
	CacheWrite1h *float64 `json:"cw1h,omitempty"`
}

type savedRate struct {
	Input        float64     `json:"in"`
	Output       float64     `json:"out"`
	CacheRead    float64     `json:"cr"`
	CacheWrite   *float64    `json:"cw,omitempty"`
	CacheWrite1h *float64    `json:"cw1h,omitempty"`
	Tiers        []savedTier `json:"tiers,omitempty"`
}

type savedPrices struct {
	Schema    int                  `json:"schema"`
	FetchedAt time.Time            `json:"fetched_at"`
	Rates     map[string]savedRate `json:"rates"`
}

func (b *Book) save(rates map[string]Rate, at time.Time) error {
	out := savedPrices{Schema: fileSchema, FetchedAt: at, Rates: make(map[string]savedRate, len(rates))}
	for key, r := range rates {
		saved := savedRate{Input: r.Input, Output: r.Output, CacheRead: r.CacheRead, CacheWrite: r.CacheWrite, CacheWrite1h: r.CacheWrite1h}
		for _, t := range r.Tiers {
			saved.Tiers = append(saved.Tiers, savedTier(t))
		}
		out.Rates[key] = saved
	}
	data, err := json.Marshal(out)
	if err != nil {
		return err
	}
	return consoledata.WriteFile(b.path, data)
}

func (b *Book) load() error {
	data, err := os.ReadFile(b.path)
	if err != nil {
		return err
	}
	var saved savedPrices
	if err = json.Unmarshal(data, &saved); err != nil {
		return err
	}
	if saved.Schema != fileSchema || len(saved.Rates) == 0 {
		return fmt.Errorf("unknown price file version %d", saved.Schema)
	}
	rates := make(map[string]Rate, len(saved.Rates))
	for key, r := range saved.Rates {
		rate := Rate{Input: r.Input, Output: r.Output, CacheRead: r.CacheRead, CacheWrite: r.CacheWrite, CacheWrite1h: r.CacheWrite1h}
		for _, t := range r.Tiers {
			rate.Tiers = append(rate.Tiers, Tier(t))
		}
		rates[key] = rate
	}
	b.use(rates, saved.FetchedAt)
	return nil
}
