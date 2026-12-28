package management

import (
	"bytes"
	"context"
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/registry"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
)

type usageConsole struct {
	*Handler
	engine *gin.Engine
}

// newUsageConsole starts the recorder in temporary folders, without the price feed.
func newUsageConsole(t *testing.T) usageConsole {
	t.Helper()
	gin.SetMode(gin.TestMode)
	t.Setenv("HOME", t.TempDir()) // where the Mac app's history would be
	t.Setenv("WRITABLE_PATH", t.TempDir())
	h := NewHandler(&config.Config{}, "", coreauth.NewManager(nil, nil, nil))
	_, settings := h.ConsoleData()
	off := false
	if _, err := settings.Update(consoledata.Patch{PricesAutoUpdate: &off}); err != nil {
		t.Fatal(err)
	}
	h.StartConsoleUsage()
	t.Cleanup(func() {
		h.StopConsoleUsage()
		currentUsage.Store(nil)
	})
	engine := gin.New()
	engine.GET("/usage/summary", h.GetUsageSummary)
	engine.GET("/usage/rows", h.GetUsageRows)
	engine.GET("/usage/requests", h.GetUsageRequests)
	engine.DELETE("/usage", h.DeleteUsage)
	engine.GET("/pricing", h.GetPricing)
	engine.POST("/pricing/refresh", h.RefreshPricing)
	engine.GET("/console-settings", h.GetConsoleSettings)
	engine.PATCH("/console-settings", h.PatchConsoleSettings)
	return usageConsole{h, engine}
}

func (u usageConsole) call(t *testing.T, method, path, body string, status int, out any) {
	t.Helper()
	w := httptest.NewRecorder()
	u.engine.ServeHTTP(w, httptest.NewRequest(method, path, bytes.NewBufferString(body)))
	if w.Code != status {
		t.Fatalf("%s %s = %d %s, want %d", method, path, w.Code, w.Body, status)
	}
	if out != nil {
		if err := json.Unmarshal(w.Body.Bytes(), out); err != nil {
			t.Fatal(err)
		}
	}
}

func (u usageConsole) record(r usage.Record) {
	currentUsage.Load().ledger.HandleUsage(context.Background(), r)
}

func almost(a, b float64) bool { return math.Abs(a-b) < 1e-9 }

func TestUsageSummaryOfTheRouter(t *testing.T) {
	u := newUsageConsole(t)
	for _, auth := range []*coreauth.Auth{
		{ID: "one.json", FileName: "one.json", Provider: "claude", Metadata: map[string]any{"email": "one@example.com"}},
		{ID: "codex:apikey:abc", Provider: "codex", Label: "codex-apikey", Attributes: map[string]string{"api_key": "sk-secret"}},
	} {
		if _, err := u.authManager.Register(context.Background(), auth); err != nil {
			t.Fatal(err)
		}
	}
	u.record(usage.Record{Provider: "claude", Model: "claude-opus-5-6", Alias: "opus", AuthID: "one.json", AuthType: "oauth",
		Latency: 4210 * time.Millisecond, TTFT: 620 * time.Millisecond,
		Detail: usage.Detail{InputTokens: 1000, OutputTokens: 1000, CacheReadTokens: 10_000, CacheCreationTokens: 1000, CacheCreation1hTokens: 1000}})
	u.record(usage.Record{Provider: "claude", Model: "claude-opus-5-6", AuthID: "one.json", Failed: true, Fail: usage.Failure{StatusCode: 429, Body: "secret words"}})
	u.record(usage.Record{Provider: "codex", Model: "mystery-1", AuthID: "codex:apikey:abc", AuthType: "apikey", Source: "sk-secret", Detail: usage.Detail{InputTokens: 50, OutputTokens: 5}})
	u.record(usage.Record{Provider: "xai", Model: "grok-4.7", AuthID: "left.json", AuthType: "oauth", Source: "left@example.com", Detail: usage.Detail{InputTokens: 1000, OutputTokens: 100}})

	today := time.Now().UTC().Format(dayLayout)
	var got usageSummary
	u.call(t, "GET", "/usage/summary?from="+today+"&to="+today+"&tz=UTC", "", 200, &got)
	wantCost := 0.004 + 0.02 + 0.002 + 0.008 + 0.002 + 0.0006
	if got.Bucket != "hour" || !got.Recording || got.TimeZone != "UTC" || got.Totals.Requests != 3 || got.Totals.Failed != 1 ||
		got.Totals.Tokens != (usageTokens{Input: 2050, CacheRead: 10_000, CacheWrite: 1000, Output: 1105, Total: 14_155}) ||
		got.Totals.UnpricedTokens != 55 || !almost(got.Totals.CostUSD, wantCost) {
		t.Errorf("summary = %+v", got)
	}
	if len(got.Sources) != 1 || got.Sources[0].ID != "router" || got.Sources[0].FirstDay != today || got.Previous.Complete {
		t.Errorf("sources = %+v, previous = %+v", got.Sources, got.Previous)
	}
	if len(got.Buckets) == 0 {
		t.Fatal("no hours")
	}
	if at, err := time.Parse(time.RFC3339, got.Buckets[0].Start); err != nil || at.Minute() != 0 {
		t.Errorf("hour = %q, %v", got.Buckets[0].Start, err)
	}
	if p := got.Providers[0]; p.Provider != "claude" || p.Label != "Claude" || p.Fidelity != "exact" || p.Failed != 1 {
		t.Errorf("providers = %+v", got.Providers)
	}
	models := map[string]usageModelRow{}
	for _, m := range got.Models {
		models[m.Model] = m
	}
	if m := models["claude-opus-5-6"]; m.Price == nil || *m.Price != (usagePrice{4, 20}) {
		t.Errorf("Opus = %+v", m)
	}
	if m := models["mystery-1"]; m.Price != nil || m.UnpricedTokens != 55 || m.CostUSD != 0 {
		t.Errorf("a model without a price = %+v", m)
	}
	accounts := map[string]usageAccountRow{}
	for _, a := range got.Accounts {
		accounts[a.Account] = a
	}
	if a := accounts["one.json"]; !a.Present || a.Label != "one@example.com" || a.Requests != 1 {
		t.Errorf("account = %+v", a)
	}
	if a := accounts["codex:apikey:abc"]; a.Label != "Codex API key" {
		t.Errorf("key account = %+v", a)
	}
	if a := accounts["left.json"]; a.Present || a.Label != "left@example.com" || a.Provider != "grok" {
		t.Errorf("removed account = %+v", a)
	}

	var week usageSummary
	from := time.Now().UTC().AddDate(0, 0, -6).Format(dayLayout)
	u.call(t, "GET", "/usage/summary?from="+from+"&to="+today+"&tz=UTC", "", 200, &week)
	if week.Bucket != "day" || len(week.Buckets) != 1 || week.Buckets[0].Start != today || week.Previous.To != time.Now().UTC().AddDate(0, 0, -7).Format(dayLayout) {
		t.Errorf("week = %+v", week)
	}

	var rows struct {
		Days []struct {
			Date   string
			Models []usageDailyModelRow
		}
	}
	u.call(t, "GET", "/usage/rows?from="+from+"&to="+today+"&tz=UTC", "", 200, &rows)
	if len(rows.Days) != 1 || rows.Days[0].Date != today || len(rows.Days[0].Models) != 3 || rows.Days[0].Models[0].ProviderName != "Claude" || rows.Days[0].Models[0].VolumeUnit != "tokens" {
		t.Errorf("rows = %+v", rows)
	}

	var raw json.RawMessage
	u.call(t, "GET", "/usage/requests?limit=3", "", 200, &raw)
	if text := string(raw); strings.Contains(text, "secret") {
		t.Errorf("requests hold %s", text)
	}
	if !strings.Contains(string(raw), `"ttft_ms":null`) {
		t.Errorf("an unknown time is not null: %s", raw)
	}
	var requests struct{ Requests []usageRequest }
	u.call(t, "GET", "/usage/requests", "", 200, &requests)
	if r := requests.Requests; len(r) != 4 || r[3].LatencyMS != 4210 || r[3].TTFTMS == nil || *r[3].TTFTMS != 620 || r[2].TTFTMS != nil || r[3].RequestedModel != "opus" || r[3].Status != 200 ||
		r[2].OK || r[2].Reason != "rate_limited" || r[2].Status != 429 || r[1].CostUSD != nil || r[0].CostUSD == nil || r[0].ID <= r[1].ID {
		t.Errorf("requests = %+v", r)
	}

	u.call(t, "DELETE", "/usage", "", 200, nil)
	u.call(t, "GET", "/usage/summary?tz=UTC", "", 200, &raw)
	for _, list := range []string{`"sources":[]`, `"buckets":[]`, `"providers":[]`, `"models":[]`, `"accounts":[]`, `"notes":[]`} {
		if !strings.Contains(string(raw), list) {
			t.Errorf("%s is missing from %s", list, raw)
		}
	}
}

func TestUsageSummaryRefusesBadRanges(t *testing.T) {
	u := newUsageConsole(t)
	for query, want := range map[string]string{
		"from=2026-12-28&to=2026-12-27":              "Choose a start day before the end day.",
		"from=2026-12-27&to=2026-12-28&tz=Mars/Base": "That time zone is not known.",
		"from=2026-12-27&to=2026-12-28&tz=Local":     "That time zone is not known.",
		"from=2026-02-30&to=2026-12-28":              "Write the date as year-month-day, for example 2026-01-31.",
		"from=2025-01-01&to=2026-12-28":              "Choose 400 days or fewer.",
	} {
		var got struct{ Error string }
		u.call(t, "GET", "/usage/summary?"+query, "", 400, &got)
		if got.Error != want {
			t.Errorf("%s: %q, want %q", query, got.Error, want)
		}
	}
	u.call(t, "GET", "/usage/summary?from=2025-11-25&to=2026-12-29&tz=Asia/Kathmandu", "", 200, nil) // exactly 400 days
}

func TestUsageSummaryOfTheMacAppSeparatesUnits(t *testing.T) {
	u := newUsageConsole(t)
	folder := filepath.Join(os.Getenv("HOME"), "Library", "Application Support", "VibeRouter")
	if err := os.MkdirAll(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, usageDailyFileName), []byte(swiftEncodedFixture), 0o600); err != nil {
		t.Fatal(err)
	}
	var got usageSummary
	u.call(t, "GET", "/usage/summary?from=2026-07-24&to=2026-07-30&source=device&tz=Mars/Base", "", 200, &got)
	if got.Totals.Tokens != (usageTokens{Input: 1_300_000, CacheRead: 900_000, Output: 42_000, Total: 2_242_000}) ||
		got.Totals.EstimatedTokens != 91_000 || !almost(got.Totals.Credits, 4.2) || got.Totals.Requests != 98 || got.Totals.Failed != 0 ||
		!almost(got.Totals.CostUSD, 5.2+0.55+0.168) || got.Totals.UnpricedTokens != 0 {
		t.Errorf("totals = %+v", got.Totals)
	}
	if len(got.Buckets) != 1 || got.Buckets[0].Start != "2026-07-30" || len(got.Buckets[0].Providers) != 3 || len(got.Accounts) != 0 {
		t.Errorf("buckets = %+v", got.Buckets)
	}
	if len(got.Notes) != 1 || !strings.HasPrefix(got.Notes[0], "Grok CLI: approximate") {
		t.Errorf("notes = %q", got.Notes)
	}
	for _, m := range got.Models {
		if m.Provider == "kiro" && m.Price != nil {
			t.Errorf("credits have a token price: %+v", m)
		}
	}
	u.call(t, "GET", "/usage/summary?from=2026-07-30&to=2026-07-30&source=device", "", 200, &got)
	if len(got.Buckets) != 0 || got.Bucket != "hour" {
		t.Errorf("a single day has buckets %+v", got.Buckets)
	}
	// The router's summary says that the other source has data, and adds nothing from it.
	u.call(t, "GET", "/usage/summary?from=2026-07-30&to=2026-07-30", "", 200, &got)
	if got.Totals.Requests != 0 || len(got.Sources) != 1 || got.Sources[0].ID != "device" || got.Sources[0].LastDay != "2026-07-30" {
		t.Errorf("router summary = %+v", got)
	}
	var rows struct {
		Days []struct{ Models []usageDailyModelRow }
	}
	u.call(t, "GET", "/usage/rows?from=2026-07-01&to=2026-07-30&source=device", "", 200, &rows)
	if len(rows.Days) != 1 || len(rows.Days[0].Models) != 3 || rows.Days[0].Models[2].TotalVolume != 4200 || rows.Days[0].Models[2].VolumeUnit != "credits" {
		t.Errorf("rows = %+v", rows)
	}
}

func TestPricingUsesTheIdsOfTheModelList(t *testing.T) {
	u := newUsageConsole(t)
	reg := registry.GetGlobalRegistry()
	reg.RegisterClient("pricing-test", "claude", []*registry.ModelInfo{{ID: "claude-haiku-5-5"}, {ID: "Kiro/Claude-Opus-5.5"}, {ID: "aion-2.0"}, {ID: "tiny:free"}, {ID: "x-free"}, {ID: "gpt-5.4"}, {ID: "gemini-3.1-flash-image"}, {ID: "gemini-3.8-flash"}})
	t.Cleanup(func() { reg.UnregisterClient("pricing-test") })
	var got struct {
		Models     map[string]modelPrice
		Unpriced   []string
		AutoUpdate bool   `json:"auto_update"`
		UpdatedAt  string `json:"updated_at"`
		PerTokens  int    `json:"per_tokens"`
	}
	u.call(t, "GET", "/pricing", "", 200, &got)
	haiku := got.Models["claude-haiku-5-5"]
	if haiku.Input != 0.1 || haiku.From != "builtin" || !almost(*haiku.CacheWrite1h, 0.2) || len(haiku.Tiers) != 1 || haiku.Tiers[0].AbovePromptTokens != 100_000 || !almost(haiku.Tiers[0].Output, 2.5) {
		t.Errorf("Haiku = %+v", haiku)
	}
	if got.Models["Kiro/Claude-Opus-5.5"].Output != 20 || got.Models["x-free"].From != "free" || got.Models["gpt-5.4"].CacheWrite != nil || len(got.Models) != 6 {
		t.Errorf("models = %+v", got.Models)
	}
	if image := got.Models["gemini-3.1-flash-image"]; image.ImageOutput == nil || *image.ImageOutput != 60 || image.Output != 3 || haiku.ImageOutput != nil {
		t.Errorf("image model = %+v", image)
	}
	inForce := 0.75
	if !time.Now().Before(time.Date(2027, 1, 1, 8, 0, 0, 0, time.UTC)) {
		inForce = 1.5
	}
	if flash := got.Models["gemini-3.8-flash"]; flash.Input != inForce {
		t.Errorf("Gemini 3.8 Flash = %+v, want the price in force now, %v", flash, inForce)
	}
	if len(got.Unpriced) != 2 || got.Unpriced[0] != "aion-2.0" || got.AutoUpdate || got.UpdatedAt != "" || got.PerTokens != 1_000_000 {
		t.Errorf("pricing = %+v", got)
	}

	u.cfg.ProxyURL = "http://127.0.0.1:1" // nothing answers there
	var failed struct{ Error string }
	u.call(t, "POST", "/pricing/refresh", "", http.StatusBadGateway, &failed)
	if failed.Error != "The price list could not be reached. The saved prices are still used." {
		t.Errorf("error = %q", failed.Error)
	}
}

func TestConsoleSettings(t *testing.T) {
	u := newUsageConsole(t)
	var got map[string]any
	u.call(t, "PATCH", "/console-settings", `{"usage_keep_days": 90}`, 200, &got)
	if len(got) != 8 || got["auto_start_codex"] != false || got["auto_start_wait_minutes"] != 3.0 || got["usage_keep_days"] != 90.0 || got["usage_recording"] != true || got["limits_refresh_minutes"] != 5.0 || got["usage_bytes"] != 0.0 {
		t.Errorf("settings = %v", got)
	}
	for _, body := range []string{`{"usage_keep_days": 6}`, `{"limits_refresh_minutes": 31}`, `{"status_refresh_minutes": 1}`, `{"usage_recording": "yes"}`, `{`} {
		u.call(t, "PATCH", "/console-settings", body, 400, nil)
	}
	u.call(t, "PATCH", "/console-settings", `{"usage_recording": false}`, 200, nil)
	u.record(usage.Record{Provider: "claude", Model: "claude-opus-5-6"})
	var summary usageSummary
	u.call(t, "GET", "/usage/summary", "", 200, &summary)
	if summary.Recording || summary.Totals.Requests != 0 {
		t.Errorf("recorded while off: %+v", summary.Totals)
	}
}

func TestUsageBeforeTheServerIsReady(t *testing.T) {
	gin.SetMode(gin.TestMode)
	h := &Handler{}
	w := httptest.NewRecorder()
	c, _ := gin.CreateTestContext(w)
	c.Request = httptest.NewRequest("GET", "/usage/summary", nil)
	h.GetUsageSummary(c)
	if w.Code != http.StatusServiceUnavailable {
		t.Errorf("status = %d", w.Code)
	}
}
