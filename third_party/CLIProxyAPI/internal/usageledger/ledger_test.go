package usageledger

import (
	"context"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/pricing"
	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
)

type bench struct {
	dir       string
	now       time.Time
	recording bool
	keep      int
	book      *pricing.Book
}

func newBench(t testing.TB) *bench {
	t.Helper()
	dir := t.TempDir()
	return &bench{
		dir: filepath.Join(dir, "usage"), now: time.Date(2026, 12, 28, 9, 7, 0, 0, time.UTC), recording: true, keep: 400,
		book: pricing.Open(dir, func() bool { return false }, nil),
	}
}

func (b *bench) open(t testing.TB) *Ledger {
	t.Helper()
	l := Open(Options{
		Dir: b.dir, Recording: func() bool { return b.recording }, KeepDays: func() int { return b.keep }, Cost: b.book.Cost,
		Account: func(id string) (string, string, bool) {
			if id == "gone" {
				return "", "", false
			}
			return id + ".json", id + "@example.com", true
		},
		Now: func() time.Time { return b.now },
	})
	t.Cleanup(l.Close)
	return l
}

func (b *bench) files(t testing.TB, pattern string) []string {
	t.Helper()
	found, err := filepath.Glob(filepath.Join(b.dir, pattern))
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func answered(model string, input, output int64) usage.Record {
	return usage.Record{Provider: "claude", Model: model, Alias: model, AuthID: "one", Detail: usage.Detail{InputTokens: input, OutputTokens: output}}
}

func total(l *Ledger, steps []time.Time) (f Figures) {
	for _, g := range l.Sum(steps) {
		f.Add(g.Figures)
	}
	return f
}

func utc(day string) time.Time {
	t, err := time.Parse(dayLayout, day)
	if err != nil {
		panic(err)
	}
	return t
}

func all() []time.Time { return []time.Time{utc("2020-01-01"), utc("2030-01-01")} }

func TestTokensOfEveryProviderFamily(t *testing.T) {
	images := int64(1290)
	for name, c := range map[string]struct {
		record  usage.Record
		tokens  pricing.Tokens
		billing pricing.Billing
		id      string
	}{
		"Claude leaves the cache out of input": {
			usage.Record{Provider: "claude", Model: "claude-opus-5-6", Detail: usage.Detail{
				InputTokens: 10, CachedTokens: 500, CacheReadTokens: 500, CacheCreationTokens: 90, CacheCreation1hTokens: 60, OutputTokens: 7, ReasoningTokens: 3, Speed: "fast",
			}},
			pricing.Tokens{Input: 10, CacheRead: 500, CacheWrite: 30, CacheWrite1h: 60, Output: 7}, pricing.Billing{Speed: pricing.Fast}, "claude",
		},
		"a Claude write is not a read": { // the parser copies writes to CachedTokens when nothing was read
			usage.Record{Provider: "claude", Detail: usage.Detail{InputTokens: 10, CachedTokens: 90, CacheCreationTokens: 90}},
			pricing.Tokens{Input: 10, CacheWrite: 90}, pricing.Billing{}, "claude",
		},
		"Kiro": {
			usage.Record{Provider: "kiro", Model: "kiro/claude-opus-5.5", Detail: usage.Detail{InputTokens: 10, CacheReadTokens: 5, CacheCreationTokens: 4, OutputTokens: 2}},
			pricing.Tokens{Input: 10, CacheRead: 5, CacheWrite: 4, Output: 2}, pricing.Billing{}, "kiro",
		},
		"Kiro through the Mac app": {
			usage.Record{Provider: "claude", Model: "kiro/claude-opus-5.5", Detail: usage.Detail{InputTokens: 10}},
			pricing.Tokens{Input: 10}, pricing.Billing{}, "kiro",
		},
		"Codex counts the cache in input and reasoning in output": {
			usage.Record{Provider: "codex", ServiceTier: "priority", Detail: usage.Detail{InputTokens: 100, CachedTokens: 60, CacheCreationTokens: 30, OutputTokens: 20, ReasoningTokens: 15}},
			pricing.Tokens{Input: 10, CacheRead: 60, CacheWrite: 30, Output: 20}, pricing.Billing{Speed: pricing.Fast}, "codex",
		},
		"xAI": {
			usage.Record{Provider: "xai", ServiceTier: "default", Detail: usage.Detail{InputTokens: 100, CachedTokens: 60, OutputTokens: 20, ReasoningTokens: 5}},
			pricing.Tokens{Input: 40, CacheRead: 60, Output: 20}, pricing.Billing{}, "grok",
		},
		"a compatible provider that reports more cached than sent": {
			usage.Record{Provider: "OpenRouter", Detail: usage.Detail{InputTokens: 10, CachedTokens: 60, OutputTokens: 1}},
			pricing.Tokens{CacheRead: 10, Output: 1}, pricing.Billing{}, "openrouter",
		},
		"Gemini counts thinking beside the answer": {
			usage.Record{Provider: "gemini-cli", Detail: usage.Detail{InputTokens: 100, CachedTokens: 40, OutputTokens: 20, ReasoningTokens: 5}},
			pricing.Tokens{Input: 60, CacheRead: 40, Output: 25}, pricing.Billing{}, "gemini",
		},
		"Antigravity": {
			usage.Record{Provider: "antigravity", Detail: usage.Detail{InputTokens: 100, CachedTokens: 40, OutputTokens: 20, ReasoningTokens: 5}},
			pricing.Tokens{Input: 60, CacheRead: 40, Output: 25}, pricing.Billing{}, "antigravity",
		},
		"Gemini with images": {
			usage.Record{Provider: "gemini", Model: "gemini-3.1-flash-image", Detail: usage.Detail{InputTokens: 10, OutputTokens: 1300, ReasoningTokens: 5, ImageOutputTokens: &images}},
			pricing.Tokens{Input: 10, Output: 15, ImageOutput: 1290}, pricing.Billing{}, "gemini",
		},
		"an image model that does not split its output": {
			usage.Record{Provider: "antigravity", Model: "gemini-3-pro-image-preview", Detail: usage.Detail{InputTokens: 10, OutputTokens: 1300, ReasoningTokens: 5}},
			pricing.Tokens{Input: 10, Output: 5, UnknownOutput: 1300}, pricing.Billing{}, "antigravity",
		},
	} {
		tokens, billing := measure(c.record)
		if tokens != c.tokens || billing != c.billing {
			t.Errorf("%s: %+v %+v, want %+v %+v", name, tokens, billing, c.tokens, c.billing)
		}
		if id := providerID(c.record); id != c.id {
			t.Errorf("%s: provider %q, want %q", name, id, c.id)
		}
	}
}

func TestOneHourWritesAreRecordedAtTwiceTheInputPrice(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	record := answered("claude-opus-5-6", 0, 0)
	record.Detail.CacheCreationTokens, record.Detail.CacheCreation1hTokens = 200_000, 100_000
	l.HandleUsage(context.Background(), record)
	got := total(l, all())
	if math.Abs(got.CostUSD-(0.5+0.8)) > 1e-9 || got.Tokens.CacheWrite != 200_000 {
		t.Fatalf("recorded %+v", got)
	}
}

func TestImageOutputIsPricedOrLeftOut(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	images := int64(1000)
	record := usage.Record{Provider: "gemini", Model: "gemini-3.1-flash-image", AuthID: "one", Detail: usage.Detail{InputTokens: 1000, OutputTokens: 1000, ImageOutputTokens: &images}}
	l.HandleUsage(context.Background(), record)
	record.Detail.ImageOutputTokens = nil
	l.HandleUsage(context.Background(), record)
	check := func(l *Ledger) {
		t.Helper()
		got := total(l, all())
		if math.Abs(got.CostUSD-(0.0005+0.06+0.0005)) > 1e-9 || got.UnpricedTokens != 1000 || got.Tokens.Output != 2000 {
			t.Errorf("recorded %+v", got)
		}
	}
	check(l)
	if recent := l.Recent(2); recent[0].Priced || !recent[1].Priced {
		t.Errorf("recent = %+v", recent)
	}
	l.Close()
	check(b.open(t))
}

// A request that starts before the price changes and ends after it costs the old price.
func TestCostUsesTheTimeOfTheRequest(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	change := time.Date(2027, 1, 1, 8, 0, 0, 0, time.UTC) // midnight, Pacific time
	b.now = change.Add(time.Minute)
	for _, asked := range []time.Time{change.Add(-time.Minute), change} {
		record := answered("gemini-3.8-flash", 1_000_000, 0)
		record.Provider, record.RequestedAt = "gemini", asked
		l.HandleUsage(context.Background(), record)
	}
	if r := l.Recent(2); r[1].CostUSD != 0.75 || r[0].CostUSD != 1.5 {
		t.Errorf("costs = %v then %v, want 0.75 then 1.5", r[1].CostUSD, r[0].CostUSD)
	}
}

func TestDaysInEveryTimeZone(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	at := func(when string, input int64) {
		b.now, _ = time.Parse(time.RFC3339, when)
		l.HandleUsage(context.Background(), answered("claude-opus-5-6", input, 0))
	}
	check := func(zone, from, to string, want ...int64) {
		t.Helper()
		loc, err := time.LoadLocation(zone)
		if err != nil {
			t.Fatal(err)
		}
		got := make([]int64, len(want))
		steps := Days(utc(from), utc(to), loc)
		if len(steps) != len(want)+1 {
			t.Fatalf("%s has %d days, want %d", zone, len(steps)-1, len(want))
		}
		for _, g := range l.Sum(steps) {
			got[g.Step] += g.Tokens.Input
		}
		if fmt.Sprint(got) != fmt.Sprint(want) {
			t.Errorf("%s %s to %s = %v, want %v", zone, from, to, got, want)
		}
	}
	// Midnight is 18:30 UTC in Kolkata and 18:15 UTC in Kathmandu.
	at("2026-12-26T18:14:59Z", 1)
	at("2026-12-26T18:15:00Z", 10)
	at("2026-12-26T18:29:59Z", 100)
	at("2026-12-26T18:30:00Z", 1000)
	at("2026-12-27T18:29:59Z", 10000)
	check("UTC", "2026-12-26", "2026-12-27", 1111, 10000)
	check("Asia/Kolkata", "2026-12-26", "2026-12-28", 111, 11000, 0)
	check("Asia/Kathmandu", "2026-12-26", "2026-12-28", 1, 1110, 10000)

	// New York falls back on 2027-11-07, which lasts 25 hours, and springs forward on 2027-03-14.
	at("2027-03-14T04:59:00Z", 1)
	at("2027-03-14T05:00:00Z", 2)
	at("2027-03-15T03:59:00Z", 4)
	at("2027-03-15T04:00:00Z", 8)
	at("2027-11-07T03:59:00Z", 1)
	at("2027-11-07T04:00:00Z", 2)
	at("2027-11-08T04:59:00Z", 4)
	at("2027-11-08T05:00:00Z", 8)
	check("America/New_York", "2027-03-13", "2027-03-15", 1, 6, 8)
	check("America/New_York", "2027-11-06", "2027-11-08", 1, 6, 8)

	ny, _ := time.LoadLocation("America/New_York")
	for day, hours := range map[string]int{"2027-03-14": 23, "2027-11-07": 25, "2027-06-01": 24} {
		d := Days(utc(day), utc(day), ny)
		if got := len(Hours(d[0], d[1], ny)) - 1; got != hours {
			t.Errorf("%s has %d hours, want %d", day, got, hours)
		}
	}
	kathmandu, _ := time.LoadLocation("Asia/Kathmandu")
	d := Days(utc("2026-12-27"), utc("2026-12-27"), kathmandu)
	if h := Hours(d[0], d[1], kathmandu); len(h) != 25 || h[1].In(kathmandu).Format("15:04") != "01:00" {
		t.Errorf("hours in Kathmandu = %v", h)
	}
	// Midnight does not exist on this day in Havana, and comes twice in autumn.
	havana, _ := time.LoadLocation("America/Havana")
	if got := StartOfDay(2020, 3, 8, havana).In(havana); got.Day() != 8 || got.Hour() != 1 {
		t.Errorf("the day starts at %v", got)
	}
	if first := StartOfDay(2020, 11, 1, havana); first.Add(time.Hour).In(havana).Hour() != 0 {
		t.Errorf("the day starts at %v, which is the second midnight", first.In(havana))
	}
}

func TestRestartKeepsEverything(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	for day := range 3 {
		b.now = time.Date(2026, 12, 26+day, 9, 0, 0, 0, time.UTC)
		l.HandleUsage(context.Background(), answered("claude-opus-5-6", 1000, 500))
		failed := answered("mystery-model", 0, 0)
		failed.Failed, failed.Fail = true, usage.Failure{StatusCode: 429, Body: "quota"}
		l.HandleUsage(context.Background(), failed)
	}
	unpriced := answered("mystery-model", 70, 7)
	l.HandleUsage(context.Background(), unpriced)
	want := l.Sum(all())
	l.Close()
	if raw, totals := b.files(t, "*.jsonl"), b.files(t, "*.totals"); len(raw) != 1 || len(totals) != 2 {
		t.Fatalf("files = %v %v, want one open day and two compacted ones", raw, totals)
	}
	if json := b.files(t, "*.json"); len(json) != 0 {
		t.Fatalf("%v could be taken for sign-ins", json)
	}
	for _, file := range b.files(t, "*") {
		if info, _ := os.Stat(file); info.Mode().Perm() != 0o600 {
			t.Errorf("%s has mode %v", file, info.Mode())
		}
	}
	if info, _ := os.Stat(b.dir); info.Mode().Perm() != 0o700 {
		t.Errorf("the folder has mode %v", info.Mode())
	}

	for _, now := range []time.Time{b.now, b.now.AddDate(0, 0, 5), b.now.AddDate(0, 0, 5)} { // the same day, then later
		b.now = now
		again := b.open(t)
		if got := again.Sum(all()); fmt.Sprint(got) != fmt.Sprint(want) {
			t.Fatalf("after a restart on %v:\n%+v, want\n%+v", now, got, want)
		}
		if len(again.Recent(10)) != 0 {
			t.Error("recent requests are only in memory")
		}
		again.Close()
	}
	got := total(l, all())
	if got.Requests != 4 || got.Failed != 3 || got.UnpricedTokens != 77 || got.Tokens.Total() != 4577 || math.Abs(got.CostUSD-3*0.014) > 1e-9 {
		t.Errorf("totals = %+v", got)
	}
}

func TestLinesAreNotCountedTwice(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 5, 0))
	l.Close()
	raw := b.files(t, "*.jsonl")[0]
	lines, _ := os.ReadFile(raw)

	b.now = b.now.AddDate(0, 0, 1)
	b.open(t).Close()
	if err := os.WriteFile(raw, lines, 0o600); err != nil { // the power went out before the lines were removed
		t.Fatal(err)
	}
	l = b.open(t)
	if got := total(l, all()).Tokens.Input; got != 5 {
		t.Errorf("counted %d tokens, want 5", got)
	}
	if left := b.files(t, "*.jsonl"); len(left) != 0 {
		t.Errorf("%v is left", left)
	}
	// A Raspberry Pi has no clock of its own, so the date can go back for a while.
	b.now = b.now.AddDate(0, 0, -1)
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 7, 0))
	b.now = b.now.AddDate(0, 0, 1)
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 9, 0))
	l.Close()
	if got := total(b.open(t), all()).Tokens.Input; got != 21 {
		t.Errorf("counted %d tokens after the clock went back, want 21", got)
	}
}

func TestDamagedLinesAreLeftOut(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 5, 0))
	l.Close()
	raw := b.files(t, "*.jsonl")[0]
	file, err := os.OpenFile(raw, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = file.WriteString("not json\n\x00\x00\x00\n{\"t\":1798448820000,\"p\":\"cla") // a torn last line
	_ = file.Close()

	l = b.open(t)
	if l.damaged != 3 {
		t.Errorf("%d damaged lines, want 3", l.damaged)
	}
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 6, 0))
	l.Close()
	l = b.open(t)
	if got := total(l, all()).Tokens.Input; got != 11 || l.damaged != 3 {
		t.Errorf("read %d tokens and %d damaged lines, want 11 and 3", got, l.damaged)
	}
}

func TestOldDaysAreDropped(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	end := b.now
	for ago := 40; ago >= 0; ago -= 10 {
		b.now = end.AddDate(0, 0, -ago)
		l.HandleUsage(context.Background(), answered("claude-opus-5-6", 1, 0))
	}
	if got := total(l, all()).Tokens.Input; got != 5 {
		t.Fatalf("recorded %d days, want 5", got)
	}
	b.keep = 20
	l.DropOld()
	if got := total(l, all()).Tokens.Input; got != 3 {
		t.Errorf("kept %d days, want 3", got)
	}
	if files := b.files(t, "*.totals"); len(files) != 2 {
		t.Errorf("files = %v", files)
	}
	l.Close()
	b.now = end.AddDate(0, 0, 15)
	if got := total(b.open(t), all()).Tokens.Input; got != 1 {
		t.Errorf("a restart kept %d days, want 1", got)
	}
}

func TestNothingPrivateIsWritten(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	for _, id := range []string{"one", "gone"} {
		l.HandleUsage(context.Background(), usage.Record{
			Provider: "codex", Model: "gpt-6-sol", Alias: "my-model", AuthID: id, AuthType: "apikey", APIKey: "sk-client-secret", Source: "sk-provider-secret",
			Failed: true, Fail: usage.Failure{StatusCode: 400, Body: "the prompt was: secret plans"},
			ResponseHeaders: map[string][]string{"Set-Cookie": {"secret-cookie"}},
		})
	}
	l.Close()
	b.now = b.now.AddDate(0, 0, 1)
	first, _ := os.ReadFile(b.files(t, "*.jsonl")[0])
	b.open(t).Close()
	second, _ := os.ReadFile(b.files(t, "*.totals")[0])
	if text := string(first) + string(second); strings.Contains(text, "secret") || !strings.Contains(text, "my-model") {
		t.Errorf("the files hold:\n%s", text)
	}
	if recent := fmt.Sprintf("%+v", l.Recent(10)); strings.Contains(recent, "secret") {
		t.Errorf("recent requests hold %s", recent)
	}
}

func TestRecentAndRecordingSwitchAndClear(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	for i := range int64(recentLimit + 20) {
		l.HandleUsage(context.Background(), answered("claude-opus-5-6", i, 0))
	}
	recent := l.Recent(1000)
	if len(recent) != recentLimit || recent[0].Tokens.Input != recentLimit+19 || recent[recentLimit-1].Tokens.Input != 20 {
		t.Errorf("%d recent, from %d to %d", len(recent), recent[0].Tokens.Input, recent[len(recent)-1].Tokens.Input)
	}
	b.recording = false
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 1, 0))
	if got := total(l, all()).Requests; got != recentLimit+20 {
		t.Errorf("%d requests while recording was off", got)
	}
	if l.Bytes() == 0 {
		t.Error("the history has no size")
	}
	if err := l.Clear(); err != nil {
		t.Fatal(err)
	}
	if got := total(l, all()); got.Requests != 0 || len(l.Recent(10)) != 0 || len(b.files(t, "*")) != 0 || l.Bytes() != 0 {
		t.Errorf("after clearing: %+v, %v", got, b.files(t, "*"))
	}
	b.recording = true
	l.HandleUsage(context.Background(), answered("claude-opus-5-6", 3, 0))
	l.Close()
	if got := total(b.open(t), all()).Tokens.Input; got != 3 {
		t.Errorf("recorded %d after clearing, want 3", got)
	}
}

func TestReasons(t *testing.T) {
	for status, want := range map[int]string{
		429: "rate_limited", 402: "limit", 401: "sign_in", 404: "not_found", 400: "refused", 403: "refused", 500: "provider_down", 529: "provider_down", 408: "provider_down", 0: "other",
	} {
		if got := (Entry{Status: status}).Reason(); got != want {
			t.Errorf("%d is %q, want %q", status, got, want)
		}
	}
	for body, want := range map[string]string{
		"": "rate_limited",
		`{"type":"error","error":{"type":"rate_limit_error","message":"Error"}}`:                                                                           "rate_limited",
		`{"error":{"type":"rate_limit_error","message":"This request would exceed your account's rate limit. Please try again later."}}`:                   "rate_limited",
		`{"error":{"code":429,"message":"Resource has been exhausted (e.g. check quota).","status":"RESOURCE_EXHAUSTED"}}`:                                 "rate_limited",
		`{"error":{"code":429,"message":"You have exhausted your capacity on this model. Your quota will reset after 3h.","status":"RESOURCE_EXHAUSTED"}}`: "limit",
		`{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached"}}`:                                                            "limit",
	} {
		if got := (Entry{Status: 429, LimitNamed: namesLimit(body)}).Reason(); got != want {
			t.Errorf("429 with %q is %q, want %q", body, got, want)
		}
	}
	if got := (Entry{OK: true, Status: 200}).Reason(); got != "" {
		t.Errorf("an answer has the reason %q", got)
	}
}

// fill makes 200,000 totals over 90 days: 20 accounts and models in every quarter of an hour.
func fill(l *Ledger, b *bench) int {
	const days, slots = 90, 24 * 4
	made := 0
	start := b.now.Truncate(24*time.Hour).AddDate(0, 0, -days+1)
	for d := range days {
		data := &day{}
		for s := range slots {
			for i := range 24 {
				if made == 200_000 {
					break
				}
				id := l.seriesID(series{fmt.Sprintf("account-%d.json", i%8), "claude", fmt.Sprintf("model-%d", i%6)}, "")
				data.add(row{slot: start.AddDate(0, 0, d).Unix()/slotSeconds + int64(s), series: id, requests: 1, tokens: Tokens{Input: 1}, cost: 0.01})
				made++
			}
		}
		data.close()
		l.days[start.AddDate(0, 0, d).Format(dayLayout)] = data
	}
	return made
}

func TestNinetyDaysAreSummedFromMemory(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	made := fill(l, b)
	if err := os.RemoveAll(b.dir); err != nil {
		t.Fatal(err)
	}
	zone, _ := time.LoadLocation("Asia/Kolkata")
	steps := Days(b.now.AddDate(0, 0, -89), b.now.AddDate(0, 0, 1), zone)
	begun := time.Now()
	got := total(l, append(steps[:0:0], steps...))
	took := time.Since(begun)
	rows := 0
	for _, d := range l.days {
		rows += len(d.rows)
	}
	t.Logf("%d totals in %d rows summed in %v", made, rows, took)
	if got.Requests < int64(made)*98/100 || took > time.Second {
		t.Errorf("summed %d of %d in %v", got.Requests, made, took)
	}
	if _, err := os.Stat(b.dir); !os.IsNotExist(err) {
		t.Error("the sum touched the disk")
	}
}

func BenchmarkSumNinetyDays(b *testing.B) {
	w := newBench(b)
	l := w.open(b)
	fill(l, w)
	steps := Days(w.now.AddDate(0, 0, -89), w.now, time.UTC)
	for b.Loop() {
		l.Sum(steps)
	}
}

func TestUseFromManyGoroutines(t *testing.T) {
	b := newBench(t)
	l := b.open(t)
	var running atomic.Int32
	done := make(chan struct{})
	for range 4 {
		running.Add(1)
		go func() {
			for range 200 {
				l.HandleUsage(context.Background(), answered("claude-opus-5-6", 1, 0))
				l.Sum(all())
				l.Recent(5)
				l.Span()
			}
			if running.Add(-1) == 0 {
				close(done)
			}
		}()
	}
	<-done
	if got := total(l, all()).Requests; got != 800 {
		t.Errorf("recorded %d, want 800", got)
	}
}
