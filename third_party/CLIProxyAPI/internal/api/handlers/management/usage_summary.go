package management

import (
	"cmp"
	"context"
	"errors"
	"maps"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	_ "time/tzdata" // Windows and small Linux images have no time zone files

	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/pricing"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/usageledger"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/util"
	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
	sdkconfig "github.com/router-for-me/CLIProxyAPI/v7/sdk/config"
)

const (
	usageSourceRouter = "router"
	usageSourceDevice = "device"
	maxUsageDays      = 400
	dayLayout         = "2006-01-02"
)

// consoleUsage is what records and prices requests. A process runs one server, like the usage
// manager it listens to.
type consoleUsage struct {
	ledger *usageledger.Ledger
	prices *pricing.Book
	cancel context.CancelFunc
}

var currentUsage atomic.Pointer[consoleUsage]

// StartConsoleUsage starts recording requests and keeping prices up to date.
func (h *Handler) StartConsoleUsage() {
	dir, settings := h.ConsoleData()
	if settings == nil {
		return // ConsoleData said why
	}
	prices := pricing.Open(dir, func() bool { return settings.Get().PricesAutoUpdate }, h.consoleHTTPClient)
	ledger := usageledger.Open(usageledger.Options{
		Dir:       filepath.Join(dir, "usage"),
		Recording: func() bool { return settings.Get().UsageRecording },
		KeepDays:  func() int { return settings.Get().UsageKeepDays },
		Cost:      prices.Cost,
		Account:   h.consoleAccount,
	})
	ctx, cancel := context.WithCancel(context.Background())
	currentUsage.Store(&consoleUsage{ledger: ledger, prices: prices, cancel: cancel})
	usage.RegisterPlugin(ledger)
	go prices.Run(ctx)
}

// StopConsoleUsage writes the last records to disk. Call it after the usage manager has stopped.
func (h *Handler) StopConsoleUsage() {
	if u := currentUsage.Load(); u != nil {
		u.cancel()
		u.ledger.Close()
	}
}

// usageReady returns the recorder, or answers that the server is still starting.
func usageReady(c *gin.Context) *consoleUsage {
	u := currentUsage.Load()
	if u == nil {
		c.JSON(http.StatusServiceUnavailable, gin.H{"error": notReadyMessage})
	}
	return u
}

func (h *Handler) consoleHTTPClient() *http.Client {
	client := &http.Client{}
	h.mu.Lock()
	proxyURL := strings.TrimSpace(h.cfg.ProxyURL)
	h.mu.Unlock()
	if proxyURL != "" {
		util.SetProxy(&sdkconfig.SDKConfig{ProxyURL: proxyURL}, client)
	}
	return client
}

// consoleAccount names an account the way the account list does. Never by its API key.
func (h *Handler) consoleAccount(authID string) (name, label string, ok bool) {
	h.mu.Lock()
	manager := h.authManager
	h.mu.Unlock()
	if manager == nil {
		return "", "", false
	}
	auth, ok := manager.GetByID(authID)
	if !ok || auth == nil {
		return "", "", false
	}
	if parentID := authAttribute(auth, "gemini_virtual_parent"); parentID != "" {
		if parent, found := manager.GetByID(parentID); found && parent != nil {
			auth = parent // one Google sign-in with several projects is one account
		}
	}
	name = cmp.Or(strings.TrimSpace(auth.FileName), auth.ID)
	label = authEmail(auth)
	if label == "" {
		label = strings.TrimSpace(auth.Label)
		if provider, isKey := strings.CutSuffix(label, "-apikey"); isKey {
			label = usageProviderLabel(provider) + " API key"
		}
	}
	return name, label, true
}

// usageProviderLabel names a provider in the console, where the Mac app's "CLI" would be wrong.
func usageProviderLabel(id string) string {
	switch id {
	case "kiro":
		return "Kiro"
	case "grok":
		return "Grok"
	}
	return usageProviderDisplayName(id)
}

type usageTokens struct {
	Input      int64 `json:"input"`
	CacheRead  int64 `json:"cache_read"`
	CacheWrite int64 `json:"cache_write"`
	Output     int64 `json:"output"`
	Total      int64 `json:"total"`
}

type usageFigures struct {
	Requests        int64       `json:"requests"`
	Failed          int64       `json:"failed"`
	Tokens          usageTokens `json:"tokens"`
	EstimatedTokens int64       `json:"estimated_tokens"`
	Credits         float64     `json:"credits"`
	CostUSD         float64     `json:"cost_usd"`
	UnpricedTokens  int64       `json:"unpriced_tokens"`
}

func (f *usageFigures) add(other usageFigures) {
	f.Requests += other.Requests
	f.Failed += other.Failed
	f.Tokens.Input += other.Tokens.Input
	f.Tokens.CacheRead += other.Tokens.CacheRead
	f.Tokens.CacheWrite += other.Tokens.CacheWrite
	f.Tokens.Output += other.Tokens.Output
	f.Tokens.Total += other.Tokens.Total
	f.EstimatedTokens += other.EstimatedTokens
	f.Credits += other.Credits
	f.CostUSD += other.CostUSD
	f.UnpricedTokens += other.UnpricedTokens
}

type usageBucketProvider struct {
	Provider    string  `json:"provider"`
	Requests    int64   `json:"requests"`
	Failed      int64   `json:"failed"`
	TotalTokens int64   `json:"total_tokens"`
	CostUSD     float64 `json:"cost_usd"`
}

type usageBucket struct {
	Start     string                `json:"start"`
	Providers []usageBucketProvider `json:"providers"`
}

type usageProviderRow struct {
	Provider string `json:"provider"`
	Label    string `json:"label"`
	Fidelity string `json:"fidelity"`
	usageFigures
}

type usagePrice struct {
	Input  float64 `json:"input"`
	Output float64 `json:"output"`
}

type usageModelRow struct {
	Provider string      `json:"provider"`
	Model    string      `json:"model"`
	Price    *usagePrice `json:"price"`
	usageFigures
}

type usageAccountRow struct {
	Account  string `json:"account"`
	Provider string `json:"provider"`
	Label    string `json:"label"`
	Present  bool   `json:"present"`
	usageFigures
}

type usageSourceInfo struct {
	ID        string `json:"id"`
	FirstDay  string `json:"first_day"`
	LastDay   string `json:"last_day"`
	UpdatedAt string `json:"updated_at"`
}

type usagePrevious struct {
	From        string  `json:"from"`
	To          string  `json:"to"`
	Complete    bool    `json:"complete"`
	Requests    int64   `json:"requests"`
	TotalTokens int64   `json:"total_tokens"`
	CostUSD     float64 `json:"cost_usd"`
}

type usageSummary struct {
	Source    string             `json:"source"`
	From      string             `json:"from"`
	To        string             `json:"to"`
	TimeZone  string             `json:"time_zone"`
	Bucket    string             `json:"bucket"`
	Recording bool               `json:"recording"`
	Sources   []usageSourceInfo  `json:"sources"`
	Totals    usageFigures       `json:"totals"`
	Previous  usagePrevious      `json:"previous"`
	Buckets   []usageBucket      `json:"buckets"`
	Providers []usageProviderRow `json:"providers"`
	Models    []usageModelRow    `json:"models"`
	Accounts  []usageAccountRow  `json:"accounts"`
	Notes     []string           `json:"notes"`
}

// usageRecord is what one account did with one model in one step of the range. Both sources are
// turned into these, so they are added up the same way.
type usageRecord struct {
	step                            int
	provider, model, account, label string
	usageFigures
}

type usageQuery struct {
	from, to time.Time // calendar days, at midnight UTC
	zone     *time.Location
	zoneName string
	source   string
}

func (q usageQuery) dayCount() int { return int(q.to.Sub(q.from)/(24*time.Hour)) + 1 }

// previous is the period of the same length just before.
func (q usageQuery) previous() usageQuery {
	days := q.dayCount()
	q.from, q.to = q.from.AddDate(0, 0, -days), q.from.AddDate(0, 0, -1)
	return q
}

func readUsageQuery(c *gin.Context) (q usageQuery, problem string) {
	q.source = cmp.Or(c.Query("source"), usageSourceRouter)
	if q.source != usageSourceRouter && q.source != usageSourceDevice {
		return q, "Choose router or device as the source."
	}
	q.zone, q.zoneName = time.Local, serverTimeZone()
	if name := c.Query("tz"); name != "" && q.source == usageSourceRouter {
		zone, err := time.LoadLocation(name)
		if err != nil || name == "Local" {
			return q, "That time zone is not known."
		}
		q.zone, q.zoneName = zone, name
	}
	today := time.Now().In(q.zone).Format(dayLayout)
	to := cmp.Or(c.Query("to"), today)
	from := cmp.Or(c.Query("from"), to)
	if !isUsageDayKey(from) || !isUsageDayKey(to) {
		return q, "Write the date as year-month-day, for example 2026-01-31."
	}
	q.from, _ = time.Parse(dayLayout, from)
	q.to, _ = time.Parse(dayLayout, to)
	if q.from.After(q.to) {
		return q, "Choose a start day before the end day."
	}
	if q.dayCount() > maxUsageDays {
		return q, "Choose 400 days or fewer."
	}
	return q, ""
}

// serverTimeZone is the IANA name of this computer's time zone.
var serverTimeZone = sync.OnceValue(func() string {
	if name := strings.TrimPrefix(os.Getenv("TZ"), ":"); name != "" {
		if _, err := time.LoadLocation(name); err == nil {
			return name
		}
	}
	if target, err := filepath.EvalSymlinks("/etc/localtime"); err == nil {
		if _, name, ok := strings.Cut(filepath.ToSlash(target), "zoneinfo/"); ok {
			if _, errZone := time.LoadLocation(name); errZone == nil {
				return name
			}
		}
	}
	if data, err := os.ReadFile("/etc/timezone"); err == nil {
		name := strings.TrimSpace(string(data))
		if _, errZone := time.LoadLocation(name); errZone == nil && name != "" {
			return name
		}
	}
	return "UTC"
})

// GetUsageSummary adds up a range of days.
//
// GET /v0/management/usage/summary?from=2026-12-22&to=2026-12-28&tz=Asia/Kolkata&source=router
func (h *Handler) GetUsageSummary(c *gin.Context) {
	u := usageReady(c)
	if u == nil {
		return
	}
	q, problem := readUsageQuery(c)
	if problem != "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": problem})
		return
	}
	device, errDevice := readDeviceUsage()
	if errDevice != nil {
		if q.source == usageSourceDevice {
			log.WithError(errDevice).Error("failed to read the usage history")
			c.JSON(http.StatusInternalServerError, gin.H{"error": "The usage history could not be read. Open VibeRouter to rebuild it."})
			return
		}
		log.WithError(errDevice).Debug("the Mac app's usage history is left out")
	}

	_, settings := h.ConsoleData()
	out := usageSummary{
		Source: q.source, From: q.from.Format(dayLayout), To: q.to.Format(dayLayout), TimeZone: q.zoneName, Bucket: "day",
		Recording: settings != nil && settings.Get().UsageRecording,
		Sources:   usageSources(u.ledger, device, q.zone),
		Buckets:   []usageBucket{}, Accounts: []usageAccountRow{}, Notes: []string{},
	}
	hourly := q.from.Equal(q.to)
	if hourly {
		out.Bucket = "hour"
	}
	before := q.previous()
	out.Previous = usagePrevious{From: before.from.Format(dayLayout), To: before.to.Format(dayLayout)}
	for _, s := range out.Sources {
		// Recording may have started in the middle of its first day.
		out.Previous.Complete = out.Previous.Complete || s.ID == q.source && s.FirstDay < out.Previous.From
	}

	var records, earlier []usageRecord
	fidelity := map[string]string{}
	if q.source == usageSourceDevice {
		records, fidelity, out.Notes = deviceRecords(device, q, u.prices)
		earlier, _, _ = deviceRecords(device, before, u.prices)
		if !hourly {
			out.Buckets = bucketUsage(records, func(step int) string { return q.from.AddDate(0, 0, step).Format(dayLayout) })
		}
	} else {
		days := usageledger.Days(q.from, q.to, q.zone)
		steps, start := days, func(step int) string { return q.from.AddDate(0, 0, step).Format(dayLayout) }
		if hourly {
			steps = usageledger.Hours(days[0], days[1], q.zone)
			start = func(step int) string { return steps[step].UTC().Format(time.RFC3339) }
		}
		records = routerRecords(u.ledger.Sum(steps))
		previousDays := usageledger.Days(before.from, before.to, q.zone)
		earlier = routerRecords(u.ledger.Sum([]time.Time{previousDays[0], previousDays[len(previousDays)-1]}))
		out.Buckets = bucketUsage(records, start)
		out.Accounts = h.accountUsage(records)
	}
	for _, r := range records {
		out.Totals.add(r.usageFigures)
	}
	for _, r := range earlier {
		out.Previous.Requests += r.Requests
		out.Previous.TotalTokens += r.Tokens.Total
		out.Previous.CostUSD += r.CostUSD
	}
	out.Totals.CostUSD, out.Previous.CostUSD = roundUSD(out.Totals.CostUSD), roundUSD(out.Previous.CostUSD)
	out.Providers = providerUsage(records, q.source, fidelity)
	out.Models = modelUsage(records, q.source, u.prices)
	c.JSON(http.StatusOK, out)
}

func roundUSD(v float64) float64 { return math.Round(v*1e6) / 1e6 }

func routerRecords(groups []usageledger.Group) []usageRecord {
	out := make([]usageRecord, len(groups))
	for i, g := range groups {
		out[i] = usageRecord{step: g.Step, provider: g.Provider, model: g.Model, account: g.Account, label: g.Label, usageFigures: usageFigures{
			Requests: g.Requests, Failed: g.Failed, CostUSD: g.CostUSD, UnpricedTokens: g.UnpricedTokens,
			Tokens: usageTokens{
				Input: g.Tokens.Input, CacheRead: g.Tokens.CacheRead, CacheWrite: g.Tokens.CacheWrite, Output: g.Tokens.Output, Total: g.Tokens.Total(),
			},
		}}
	}
	return out
}

func usageSources(ledger *usageledger.Ledger, device *usageDailyFile, zone *time.Location) []usageSourceInfo {
	out := []usageSourceInfo{}
	if first, last, updated, ok := ledger.Span(); ok {
		out = append(out, usageSourceInfo{
			ID: usageSourceRouter, FirstDay: first.In(zone).Format(dayLayout), LastDay: last.In(zone).Format(dayLayout),
			UpdatedAt: updated.UTC().Format(time.RFC3339),
		})
	}
	if device != nil {
		if days := usageDailyAvailableDays(device.Days); len(days) > 0 {
			out = append(out, usageSourceInfo{
				ID: usageSourceDevice, FirstDay: days[0], LastDay: days[len(days)-1],
				UpdatedAt: time.Unix(int64(device.UpdatedAt), 0).UTC().Format(time.RFC3339),
			})
		}
	}
	return out
}

func bucketUsage(records []usageRecord, start func(step int) string) []usageBucket {
	type key struct {
		step     int
		provider string
	}
	sums := map[key]*usageBucketProvider{}
	steps := map[int][]*usageBucketProvider{}
	for _, r := range records {
		k := key{r.step, r.provider}
		if sums[k] == nil {
			sums[k] = &usageBucketProvider{Provider: r.provider}
			steps[r.step] = append(steps[r.step], sums[k])
		}
		sums[k].Requests += r.Requests
		sums[k].Failed += r.Failed
		sums[k].TotalTokens += r.Tokens.Total
		sums[k].CostUSD += r.CostUSD
	}
	out := []usageBucket{}
	for _, step := range slices.Sorted(maps.Keys(steps)) {
		bucket := usageBucket{Start: start(step)}
		slices.SortFunc(steps[step], func(a, b *usageBucketProvider) int { return cmp.Compare(a.Provider, b.Provider) })
		for _, p := range steps[step] {
			p.CostUSD = roundUSD(p.CostUSD)
			bucket.Providers = append(bucket.Providers, *p)
		}
		out = append(out, bucket)
	}
	return out
}

// groupUsage adds up the records with the same key, the most expensive group first.
func groupUsage[K comparable](records []usageRecord, key func(usageRecord) K) (keys []K, sums map[K]*usageFigures) {
	sums = map[K]*usageFigures{}
	for _, r := range records {
		k := key(r)
		if sums[k] == nil {
			sums[k] = &usageFigures{}
			keys = append(keys, k)
		}
		sums[k].add(r.usageFigures)
	}
	for _, f := range sums {
		f.CostUSD = roundUSD(f.CostUSD)
	}
	slices.SortStableFunc(keys, func(a, b K) int {
		x, y := sums[a], sums[b]
		return cmp.Or(cmp.Compare(y.CostUSD, x.CostUSD), cmp.Compare(y.Requests, x.Requests), cmp.Compare(y.Tokens.Total, x.Tokens.Total))
	})
	return keys, sums
}

func providerUsage(records []usageRecord, source string, fidelity map[string]string) []usageProviderRow {
	keys, sums := groupUsage(records, func(r usageRecord) string { return r.provider })
	out := make([]usageProviderRow, 0, len(keys))
	for _, id := range keys {
		row := usageProviderRow{Provider: id, Label: usageProviderLabel(id), Fidelity: "exact", usageFigures: *sums[id]}
		if source == usageSourceDevice {
			row.Label, row.Fidelity = usageProviderDisplayName(id), fidelity[id]
		}
		out = append(out, row)
	}
	return out
}

func modelUsage(records []usageRecord, source string, prices *pricing.Book) []usageModelRow {
	keys, sums := groupUsage(records, func(r usageRecord) [2]string { return [2]string{r.provider, r.model} })
	out, now := make([]usageModelRow, 0, len(keys)), time.Now()
	for _, k := range keys {
		row := usageModelRow{Provider: k[0], Model: k[1], usageFigures: *sums[k]}
		// Credits are not billed by the token, and the Mac app cannot price a model that makes images.
		unusable := row.Credits != 0 || source == usageSourceDevice && pricing.SplitsOutput(k[1])
		if quote, ok := prices.Find(k[1], now); ok && !unusable {
			row.Price = &usagePrice{Input: quote.Input, Output: quote.Output}
		}
		out = append(out, row)
	}
	return out
}

func (h *Handler) accountUsage(records []usageRecord) []usageAccountRow {
	present := map[string]string{} // account name to label
	h.mu.Lock()
	manager := h.authManager
	h.mu.Unlock()
	if manager != nil {
		for _, auth := range manager.List() {
			if name, label, ok := h.consoleAccount(auth.ID); ok {
				present[name] = label
			}
		}
	}
	keys, sums := groupUsage(records, func(r usageRecord) [3]string { return [3]string{r.account, r.provider, r.label} })
	out := make([]usageAccountRow, 0, len(keys))
	for _, k := range keys {
		label, ok := present[k[0]]
		out = append(out, usageAccountRow{Account: k[0], Provider: k[1], Label: cmp.Or(label, k[2]), Present: ok, usageFigures: *sums[k]})
	}
	return out
}

// deviceFile remembers the Mac app's history until the file changes.
var deviceFile struct {
	sync.Mutex
	path    string
	size    int64
	changed time.Time
	parsed  *usageDailyFile
}

func readDeviceUsage() (*usageDailyFile, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil, err
	}
	path := filepath.Join(home, "Library", "Application Support", "VibeRouter", usageDailyFileName)
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	deviceFile.Lock()
	defer deviceFile.Unlock()
	if deviceFile.parsed != nil && deviceFile.path == path && deviceFile.size == info.Size() && deviceFile.changed.Equal(info.ModTime()) {
		return deviceFile.parsed, nil
	}
	parsed, err := loadUsageDailyFile()
	if err != nil || parsed == nil {
		return nil, err
	}
	deviceFile.path, deviceFile.size, deviceFile.changed, deviceFile.parsed = path, info.Size(), info.ModTime(), parsed
	return parsed, nil
}

// deviceRecords reads a range from the Mac app's history. Measured tokens, estimates and credits
// are different things and are never added together.
func deviceRecords(file *usageDailyFile, q usageQuery, prices *pricing.Book) (records []usageRecord, fidelity map[string]string, notes []string) {
	fidelity, notes = map[string]string{}, []string{}
	if file == nil {
		return nil, fidelity, notes
	}
	for step := range q.dayCount() {
		providers := file.Days[q.from.AddDate(0, 0, step).Format(dayLayout)]
		for _, id := range slices.Sorted(maps.Keys(providers)) {
			provider := providers[id]
			if len(provider.Models) == 0 {
				continue
			}
			if fidelity[id] == "" || provider.Fidelity != "exact" {
				fidelity[id] = provider.Fidelity
			}
			if caveat := usageFidelityCaveat(provider.Fidelity); caveat != "" {
				note := usageProviderDisplayName(id) + ": " + caveat
				if !slices.Contains(notes, note) {
					notes = append(notes, note)
				}
			}
			for _, m := range provider.Models {
				r := usageRecord{step: step, provider: id, model: m.Model}
				r.Requests, r.CostUSD = int64(m.RequestCount), m.EstimatedCostUSD
				total := int64(m.TotalVolume)
				switch m.VolumeUnit {
				case "credits":
					r.Credits = float64(total) / 1000 // the file stores thousandths
				case "estimatedTokens":
					r.EstimatedTokens = total
				default:
					r.Tokens = usageTokens{
						Input: int64(m.InputTokens), CacheRead: int64(m.CacheReadTokens), Output: int64(m.OutputTokens), Total: total,
					}
				}
				if m.VolumeUnit != "credits" && m.EstimatedCostUSD == 0 {
					if _, priced := prices.Find(m.Model, time.Now()); !priced || pricing.SplitsOutput(m.Model) {
						r.UnpricedTokens = total
					}
				}
				records = append(records, r)
			}
		}
	}
	slices.Sort(notes)
	return records, fidelity, notes
}

// GetUsageRows returns the rows of each day in the shape of /usage-daily, for the CSV file.
//
// GET /v0/management/usage/rows?from&to&tz&source
func (h *Handler) GetUsageRows(c *gin.Context) {
	u := usageReady(c)
	if u == nil {
		return
	}
	q, problem := readUsageQuery(c)
	if problem != "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": problem})
		return
	}
	type usageDay struct {
		Date   string               `json:"date"`
		Models []usageDailyModelRow `json:"models"`
	}
	rows := make([][]usageDailyModelRow, q.dayCount())
	if q.source == usageSourceDevice {
		file, err := readDeviceUsage()
		if err != nil {
			log.WithError(err).Error("failed to read the usage history")
			c.JSON(http.StatusInternalServerError, gin.H{"error": "The usage history could not be read. Open VibeRouter to rebuild it."})
			return
		}
		for step := range rows {
			if file == nil {
				break
			}
			providers := file.Days[q.from.AddDate(0, 0, step).Format(dayLayout)]
			for _, id := range slices.Sorted(maps.Keys(providers)) {
				for _, m := range providers[id].Models {
					rows[step] = append(rows[step], usageDailyModelRow{
						ProviderID: id, ProviderName: usageProviderDisplayName(id), Model: m.Model, TotalVolume: m.TotalVolume,
						VolumeUnit: m.VolumeUnit, EstimatedCostUSD: m.EstimatedCostUSD, RequestCount: m.RequestCount,
					})
				}
			}
		}
	} else {
		type key struct {
			step            int
			provider, model string
		}
		records := routerRecords(u.ledger.Sum(usageledger.Days(q.from, q.to, q.zone)))
		keys, sums := groupUsage(records, func(r usageRecord) key { return key{r.step, r.provider, r.model} })
		for _, k := range keys {
			f := sums[k]
			if f.Requests == 0 && f.Tokens.Total == 0 {
				continue // only refused attempts
			}
			rows[k.step] = append(rows[k.step], usageDailyModelRow{
				ProviderID: k.provider, ProviderName: usageProviderLabel(k.provider), Model: k.model, TotalVolume: int(f.Tokens.Total),
				VolumeUnit: "tokens", EstimatedCostUSD: f.CostUSD, RequestCount: int(f.Requests),
			})
		}
	}
	days := []usageDay{}
	for step, models := range rows {
		if len(models) > 0 {
			days = append(days, usageDay{Date: q.from.AddDate(0, 0, step).Format(dayLayout), Models: models})
		}
	}
	c.JSON(http.StatusOK, gin.H{"days": days})
}

type usageRequestTokens struct {
	Input      int64 `json:"input"`
	CacheRead  int64 `json:"cache_read"`
	CacheWrite int64 `json:"cache_write"`
	Output     int64 `json:"output"`
}

type usageRequestAccount struct {
	Name  string `json:"name"`
	Label string `json:"label"`
}

type usageRequest struct {
	ID             int64               `json:"id"`
	At             string              `json:"at"`
	Provider       string              `json:"provider"`
	Account        usageRequestAccount `json:"account"`
	Model          string              `json:"model"`
	RequestedModel string              `json:"requested_model"`
	OK             bool                `json:"ok"`
	Status         int                 `json:"status"`
	LatencyMS      int64               `json:"latency_ms"`
	TTFTMS         *int64              `json:"ttft_ms"` // null when it was not measured
	Tokens         usageRequestTokens  `json:"tokens"`
	CostUSD        *float64            `json:"cost_usd"`
	Reason         string              `json:"reason,omitempty"`
}

// GetUsageRequests lists the last attempts, the newest first. They are kept in memory only.
//
// GET /v0/management/usage/requests?limit=50
func (h *Handler) GetUsageRequests(c *gin.Context) {
	u := usageReady(c)
	if u == nil {
		return
	}
	limit, err := strconv.Atoi(c.DefaultQuery("limit", "50"))
	if err != nil || limit < 1 || limit > 200 {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Ask for 1 to 200 requests."})
		return
	}
	out := []usageRequest{}
	for _, e := range u.ledger.Recent(limit) {
		r := usageRequest{
			ID: e.ID, At: e.At.UTC().Format(time.RFC3339), Provider: e.Provider, Account: usageRequestAccount{e.Account, e.Label},
			Model: e.Model, RequestedModel: e.RequestedModel, OK: e.OK, Status: e.Status,
			LatencyMS: e.Latency.Milliseconds(),
			Tokens:    usageRequestTokens{Input: e.Tokens.Input, CacheRead: e.Tokens.CacheRead, CacheWrite: e.Tokens.CacheWrite, Output: e.Tokens.Output},
			Reason:    e.Reason(),
		}
		if e.TTFT > 0 {
			ms := e.TTFT.Milliseconds()
			r.TTFTMS = &ms
		}
		if e.Priced {
			usd := roundUSD(e.CostUSD)
			r.CostUSD = &usd
		}
		out = append(out, r)
	}
	c.JSON(http.StatusOK, gin.H{"requests": out})
}

// DeleteUsage removes the history this server recorded. The Mac app's own history stays.
func (h *Handler) DeleteUsage(c *gin.Context) {
	u := usageReady(c)
	if u == nil {
		return
	}
	if err := u.ledger.Clear(); err != nil {
		log.WithError(err).Error("failed to remove the usage history")
		c.JSON(http.StatusInternalServerError, gin.H{"error": "Some of the usage history could not be removed. Check that VibeRouter can change its data folder."})
		return
	}
	c.JSON(http.StatusOK, gin.H{"status": "ok"})
}
