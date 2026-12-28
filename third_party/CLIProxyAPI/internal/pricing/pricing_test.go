package pricing

import (
	"context"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

var december = time.Unix(1_798_000_000, 0)

func always() bool { return true }

func newBook(t *testing.T, feed string) *Book {
	t.Helper()
	b := Open(t.TempDir(), always, func() *http.Client { return http.DefaultClient })
	b.backupURL = "" // tests stay on this computer
	if feed != "" {
		rates, err := parseFeed(strings.NewReader(feed))
		if err != nil {
			t.Fatal(err)
		}
		b.use(rates, time.Now(), modelsDev)
	}
	return b
}

func near(t *testing.T, what string, got, want float64) {
	t.Helper()
	if math.Abs(got-want) > 1e-9 {
		t.Errorf("%s = %v, want %v", what, got, want)
	}
}

func cost(t *testing.T, b *Book, model string, tokens Tokens, billing Billing) float64 {
	t.Helper()
	usd, _, ok := b.Cost(model, tokens, billing, december)
	if !ok {
		t.Fatalf("%s has no price", model)
	}
	return usd
}

func TestOneHourCacheWritesCostTwiceTheInput(t *testing.T) {
	b := newBook(t, "")
	near(t, "Opus 5.5", cost(t, b, "claude-opus-5-5", Tokens{CacheWrite: 1e6, CacheWrite1h: 1e6}, Billing{}), 5+8)
	near(t, "GPT-5.4 has no write price, so input", cost(t, b, "gpt-5.4", Tokens{CacheWrite1h: 1e5}, Billing{}), 0.25)
}

func TestLongPromptPriceStartsAboveTheThreshold(t *testing.T) {
	for name, feed := range map[string]string{
		"built-in": "",
		"feed": `{"openai":{"models":{"gpt-5.6-sol":{"cost":{"input":5,"output":30,"cache_read":0.5,
			"tiers":[{"input":10,"output":45,"cache_read":1,"tier":{"type":"context","size":272001}}]}}}}}`,
	} {
		b := newBook(t, feed)
		at := Tokens{Input: 72_000, CacheRead: 200_000, Output: 1_000}
		near(t, name+" at 272,000", cost(t, b, "gpt-5.6-sol", at, Billing{}), 0.36+0.1+0.03)
		at.Input++
		near(t, name+" at 272,001", cost(t, b, "gpt-5.6-sol", at, Billing{}), 0.72001+0.2+0.045)
	}
	b := newBook(t, "")
	near(t, "Haiku 5.5 at 100,000", cost(t, b, "claude-haiku-5-5", Tokens{Input: 100_000, Output: 1000}, Billing{}), 0.0105)
	near(t, "Haiku 5.5 above", cost(t, b, "claude-haiku-5-5", Tokens{Input: 1000, CacheRead: 199_000, Output: 1000}, Billing{}), 0.0005+0.00995+0.0025)
}

func TestResellerPriceLosesToTheOwner(t *testing.T) {
	row := `{"models":{"claude-opus-5-5":{"cost":{"input":%s}}}}`
	owner := strings.Replace(row, "%s", `4,"output":20,"cache_read":0.2`, 1)
	reseller := strings.Replace(row, "%s", `2.4,"output":12,"cache_read":0.1`, 1)
	for _, feed := range []string{
		`{"anthropic":` + owner + `,"outerlabs":` + reseller + `}`,
		`{"outerlabs":` + reseller + `,"anthropic":` + owner + `}`,
	} {
		quote, ok := newBook(t, feed).Find("claude-opus-5-5", december)
		if !ok || quote.Input != 4 || quote.Output != 20 || quote.From != FromFeed {
			t.Errorf("Opus 5.5 = %+v", quote)
		}
		near(t, "write", *quote.CacheWrite, 5)
		near(t, "1-hour write", *quote.CacheWrite1h, 8)
	}
}

func TestFreeAndTiedOffers(t *testing.T) {
	rates, err := parseFeed(strings.NewReader(`{
		"zzz":{"models":{"x-ai/grok-4.6":{"cost":{"input":9,"output":9}}}},
		"aaa":{"name":"A","env":["K"],"models":{"x-ai/grok-4.6":{"cost":{"input":2,"output":6}},"odd":{"cost":"?"}}},
		"zai-coding-plan":{"models":{"glm-5.2":{"cost":{"input":0,"output":0}}}},
		"alibaba":{"models":{"glm-5.2":{"cost":{"input":2,"output":5}}}},
		"zai":{"models":{"glm-5.2":{"cost":{"input":1.4,"output":4.4}},"glm-4.7-flash":{"cost":{"input":0,"output":0}}}},
		"some":{"models":{"glm-4.7-flash":{"cost":{"input":0.06,"output":0.4}},"image-only":{"cost":null}}}
	}`))
	if err != nil {
		t.Fatal(err)
	}
	near(t, "equal sellers are taken by name", rates["grok-4-6"].Input, 2)
	near(t, "the vendor wins over a free plan", rates["glm-5-2"].Input, 1.4)
	near(t, "a missing cache price is a tenth", rates["glm-5-2"].CacheRead, 0.14)
	if rate, ok := rates["glm-4-7-flash"]; !ok || rate.Input != 0 {
		t.Errorf("the vendor's own free model = %+v, %v", rate, ok)
	}
	if len(rates) != 3 {
		t.Errorf("prices = %v", rates)
	}
}

func TestUnknownModelsHaveNoPrice(t *testing.T) {
	b := newBook(t, "")
	for _, model := range []string{
		"gpt-6.9-sol", "gpt-7", "claude-opus-7", "claude-opus-5-9", "gemini-4-neon", "grok-9", "glm-5.9", "aion-2.0",
		"gemini-unknown", "auto", "claude-opus-5-6 (unpriced)", "",
	} {
		if quote, ok := b.Find(model, december); ok {
			t.Errorf("%q was priced as %+v", model, quote.Rate)
		}
	}
	for model, input := range map[string]float64{
		"gpt-6-sol-high": 2, "gpt-5.4-2026-03-05": 2.5, "claude-opus-5-6[1m]": 4, "kiro/claude-opus-5.5": 4,
		"claude-4.6-opus-high-thinking": 5, "openai/GPT-5.4": 2.5, "claude-haiku-4-5-20251001": 1, "gemini-3.8-flash-exp-a": 0.75,
		"kimi-k3.1-pro": 2, "kimi-k3.1-pro-highspeed": 4, "kimi-k3.2-flash": 0.3, "kimi-k2.7-code-highspeed": 1.9, "gpt-6-sol-fast": 4,
	} {
		quote, ok := b.Find(model, december)
		if !ok || quote.From != FromBuiltin {
			t.Errorf("%s has no price", model)
		}
		near(t, model, quote.Input, input)
	}
	if quote, ok := b.Find("x-preview-f-free", december); !ok || quote.From != FromFree || quote.Input != 0 {
		t.Errorf("free model = %+v, %v", quote, ok)
	}
}

func TestSpeedAndServiceTiers(t *testing.T) {
	b := newBook(t, "")
	million := Tokens{Output: 100_000}
	for _, c := range []struct {
		model   string
		billing Billing
		want    float64
	}{
		{"claude-opus-5-6", ClaudeBilling("fast"), 4},
		{"claude-opus-5-6", ClaudeBilling("standard"), 2},
		{"claude-sonnet-5-6", ClaudeBilling("fast"), 1},
		{"gpt-6-sol", OpenAIBilling("priority"), 2},
		{"gpt-6-sol", OpenAIBilling("default"), 1},
		{"gpt-6-sol", OpenAIBilling("flex"), 0.5},
		{"gpt-5.5", OpenAIBilling("fast"), 7.5},
		{"gpt-6.2-sol", OpenAIBilling("ultrafast"), 3},
		{"gpt-6-sol-fast", OpenAIBilling("fast"), 2}, // charged once
	} {
		near(t, c.model, cost(t, b, c.model, million, c.billing), c.want)
	}
	later, _, _ := b.Cost("gpt-6.2-sol", million, OpenAIBilling("ultrafast"), december.AddDate(0, 3, 0))
	near(t, "ultrafast after the promotion", later, 6)
}

func TestRefreshSavesAndSurvivesFailure(t *testing.T) {
	answer := `{"openai":{"models":{"gpt-7":{"cost":{"input":3,"output":9,"cache_write":4,"tiers":[{"input":6,"output":18,"tier":{"type":"context","size":272000}}]}}}}}`
	status := http.StatusOK
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(status)
		_, _ = w.Write([]byte(answer))
	}))
	defer server.Close()
	b := newBook(t, "")
	b.url = server.URL
	if _, ok := b.Find("gpt-7", december); ok {
		t.Fatal("gpt-7 had a price before the feed")
	}
	if err := b.Refresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	if quote, ok := b.Find("gpt-7", december); !ok || quote.Input != 3 {
		t.Fatalf("a remembered miss hides the new price: %+v", quote)
	}
	for _, broken := range []func(){func() { status = http.StatusBadGateway }, func() { status = http.StatusOK; answer = answer[:60] }, func() { answer = `{}` }} {
		broken()
		if err := b.Refresh(context.Background()); err == nil {
			t.Error("a broken list was accepted")
		}
		if _, failed := b.Status(); !failed {
			t.Error("the failure is not reported")
		}
	}
	info, err := os.Stat(b.path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("prices.json = %v, %v", info, err)
	}
	again := Open(filepath.Dir(b.path), always, nil)
	if !reflect.DeepEqual(again.rates, b.rates) || !again.fetchedAt.Equal(b.fetchedAt) {
		t.Errorf("after a restart: %+v at %v, want %+v at %v", again.rates, again.fetchedAt, b.rates, b.fetchedAt)
	}
}

func TestRunFetchesOnlyWhenOnAndOld(t *testing.T) {
	fetched := make(chan struct{}, 10)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"openai":{"models":{"gpt-7":{"cost":{"input":3,"output":9}}}}}`))
		fetched <- struct{}{}
	}))
	defer server.Close()
	run := func(auto bool, fetchedAt time.Time) int {
		b := newBook(t, "")
		b.url, b.fetchedAt, b.autoUpdate = server.URL, fetchedAt, func() bool { return auto }
		ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
		defer cancel()
		b.Run(ctx)
		n := len(fetched)
		for range n {
			<-fetched
		}
		return n
	}
	if n := run(true, time.Time{}); n != 1 {
		t.Errorf("a new install fetched %d times", n)
	}
	if n := run(true, time.Now().Add(-time.Hour)); n != 0 {
		t.Errorf("fresh prices were fetched %d times", n)
	}
	if n := run(false, time.Time{}); n != 0 {
		t.Errorf("fetched %d times with updates off", n)
	}
}

func TestSecondSourceWhenTheFeedCannotBeRead(t *testing.T) {
	feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) }))
	defer feed.Close()
	backup := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"data":[
			{"id":"openai/gpt-7","pricing":{"prompt":"0.000002","completion":"0.00001","input_cache_read":"0.0000002","overrides":[{"min_prompt_tokens":272000,"prompt":"0.000004","completion":"0.000015"}]}},
			{"id":"openai/gpt-7:batch","pricing":{"prompt":"0.000001","completion":"0.000005"}},
			{"id":"~openai/gpt-7","pricing":{"prompt":"0.000009","completion":"0.000009"}},
			{"id":"openai/gpt-8","pricing":{"prompt":"0.000003","completion":"0.000009"}},
			{"id":"acme/open-1","pricing":{"prompt":"0.0000001","completion":"0.0000002"}},
			{"id":"acme/open-2","pricing":{"prompt":"0.0000001","completion":"0.0000002"}},
			{"id":"openrouter/auto","pricing":{"prompt":"-1","completion":"-1"}}]}`))
	}))
	defer backup.Close()
	b := newBook(t, `{"openai":{"models":{"gpt-7":{"cost":{"input":5,"output":25}},"gpt-8":{"cost":{"input":3,"output":9,"cache_read":0.7}}}},"acme":{"models":{"open-1":{"cost":{"input":1,"output":2}}}}}`)
	b.url, b.backupURL = feed.URL, backup.URL
	if err := b.Refresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	for model, want := range map[string][2]float64{"gpt-7": {2, 10}, "gpt-8": {3, 9}, "open-1": {1, 2}, "open-2": {0.1, 0.2}} {
		if quote, ok := b.Find(model, december); !ok || quote.Input != want[0] || quote.Output != want[1] {
			t.Errorf("%s = %+v, want %v", model, quote.Rate, want)
		}
	}
	if gpt7, _ := b.Find("gpt-7", december); gpt7.CacheRead != 0.2 || len(gpt7.Tiers) != 1 || gpt7.Tiers[0].Above != 272000 || gpt7.Tiers[0].Output != 15 {
		t.Errorf("gpt-7 = %+v", gpt7.Rate)
	}
	if gpt8, _ := b.Find("gpt-8", december); gpt8.CacheRead != 0.7 {
		t.Errorf("a price that is still right was replaced: %+v", gpt8.Rate)
	}
	if _, failed := b.Status(); failed || b.Source() != openRouter || Open(filepath.Dir(b.path), always, nil).Source() != openRouter {
		t.Errorf("failed = %v, source = %v", failed, b.Source())
	}
	backup.Close()
	if err := b.Refresh(context.Background()); err == nil {
		t.Error("both lists failed without an error")
	}
}

// Each date is the first moment of the new price.
func TestPricesFollowTheTimeOfTheRequest(t *testing.T) {
	pacific, err := time.LoadLocation("America/Los_Angeles")
	if err != nil {
		t.Fatal(err)
	}
	newYear := time.Date(2027, 1, 1, 0, 0, 0, 0, pacific)
	firstOfDecember := time.Date(2026, 12, 1, 0, 0, 0, 0, pacific)
	grokRedirect := time.Date(2026, 5, 15, 12, 0, 0, 0, pacific)
	const old, now = -time.Second, 0
	feed := `{"google":{"models":{"gemini-3.8-flash":{"cost":{"input":1.6,"output":8}},"gemini-3.7-flash":{"cost":{"input":1.6,"output":8}},
		"gemini-3.6-flash":{"cost":{"input":1.6,"output":8}},"gemini-2.5-pro":{"cost":{"input":1.6,"output":8}}}},
		"azure":{"models":{"grok-4-1-fast-reasoning":{"cost":{"input":0.2,"output":0.5}},"grok-4.1-fast":{"cost":{"input":0.2,"output":0.5}}}}}`
	for source, prices := range map[string]struct {
		book  *Book
		after float64
		from  string
	}{"built-in": {newBook(t, ""), 1.5, FromBuiltin}, "feed": {newBook(t, feed), 1.6, FromFeed}} {
		check := func(model string, at time.Time, input float64, from string) {
			t.Helper()
			quote, ok := prices.book.Find(model, at)
			if !ok || quote.Input != input || quote.From != from {
				t.Errorf("%s, %s at %v = %v from %q, want %v from %q", source, model, at, quote.Input, quote.From, input, from)
			}
		}
		for _, model := range []string{"gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.6-flash", "gemini-3.8-flash-exp-a", "gemini-2.5-pro"} {
			check(model, newYear.Add(old), 0.75, FromBuiltin)
			check(model, newYear.Add(now), prices.after, prices.from)
		}
		check("gemini-2.5-pro", firstOfDecember.Add(old), 1.25, FromBuiltin)
		check("gemini-2.5-pro", firstOfDecember, 0.75, FromBuiltin)
		for _, model := range []string{"grok-4.1-fast", "grok-4-1-fast-reasoning", "grok-4-fast-non-reasoning"} {
			check(model, grokRedirect.Add(old), 0.2, FromBuiltin)
			check(model, grokRedirect, 1.25, FromBuiltin)
		}
	}
	b := newBook(t, "")
	million := Tokens{Input: 100_000, Output: 100_000}
	before, _, _ := b.Cost("gemini-3.6-flash", million, Billing{}, newYear.Add(old))
	after, _, _ := b.Cost("gemini-3.6-flash", million, Billing{}, newYear)
	near(t, "2026", before, 0.45)
	near(t, "2027", after, 0.9)
	long := Tokens{Input: 200_001}
	wasLong, _, _ := b.Cost("gemini-2.5-pro", long, Billing{}, firstOfDecember.Add(old))
	near(t, "a long prompt to 2.5 Pro in November", wasLong, 200_001*2.5/1e6)
	near(t, "a long prompt to 2.5 Pro in December", cost(t, b, "gemini-2.5-pro", long, Billing{}), 200_001*0.75/1e6)
	near(t, "a long prompt to Grok 4.1 Fast", cost(t, b, "grok-4.1-fast", long, Billing{}), 200_001*2.5/1e6)
}

func TestImageTokensHaveTheirOwnPrice(t *testing.T) {
	feed := `{"google":{"models":{"gemini-3.1-flash-image":{"cost":{"input":0.5,"output":3}},"gemini-3-pro-image":{"cost":{"input":2,"output":12}},
		"gemini-9-flash-image":{"cost":{"input":1,"output":2}}}}}`
	for _, b := range []*Book{newBook(t, ""), newBook(t, feed)} {
		for model, want := range map[string]float64{
			"gemini-2.5-flash-image": 0.3 + 2.5 + 30, "gemini-3.1-flash-image": 0.5 + 3 + 60, "gemini-3.1-flash-image-preview": 0.5 + 3 + 60,
			"gemini-3.1-flash-lite-image": 0.25 + 1.5 + 30, "gemini-3-pro-image": 2 + 12 + 120,
		} {
			near(t, model, cost(t, b, model, Tokens{Input: 1000, Output: 1000, ImageOutput: 1000}, Billing{})*1000, want)
			usd, unpriced, ok := b.Cost(model, Tokens{Input: 1000, UnknownOutput: 1290}, Billing{}, december)
			if ok || unpriced != 1290 || usd <= 0 {
				t.Errorf("%s with an unknown split = %v, %d, %v", model, usd, unpriced, ok)
			}
			if quote, _ := b.Find(model, december); len(quote.Tiers) != 0 {
				t.Errorf("%s has a long-prompt price: %+v", model, quote.Tiers)
			}
		}
	}
	// A new image model in the feed has a text price only.
	_, unpriced, ok := newBook(t, feed).Cost("gemini-9-flash-image", Tokens{Input: 1, Output: 1, ImageOutput: 50}, Billing{}, december)
	if ok || unpriced != 50 {
		t.Errorf("a new image model: %d unpriced, %v", unpriced, ok)
	}
	for model, want := range map[string]bool{"gemini-3.1-flash-image-preview": true, "gemini-nano-banana-3": true, "gemini-3.1-flash": false, "gpt-image-2": false} {
		if SplitsOutput(model) != want {
			t.Errorf("SplitsOutput(%s) = %v", model, !want)
		}
	}
}

func TestOfficialImagePriceBeatsAReseller(t *testing.T) {
	b := newBook(t, `{"azure":{"models":{"gpt-image-2":{"cost":{"input":5,"output":10,"cache_read":1.25}}}}}`)
	usd, unpriced, ok := b.Cost("gpt-image-2", Tokens{Output: 1_000_000}, Billing{}, time.Now())
	if !ok || unpriced != 0 || usd != 30 {
		t.Fatalf("1M image tokens cost %v, %d unpriced, %v", usd, unpriced, ok)
	}
}
