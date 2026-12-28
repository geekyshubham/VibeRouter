package quota

import (
	"encoding/hex"
	"encoding/json"
	"math"
	"slices"
	"testing"
	"time"
)

// The fixtures come from the Mac app's tests: UsageLimitParsingTests, ProviderWiringTests,
// KiroProxyUsageTests, GrokUsageSyncTests, RateLimitResetTests and ClaudePlanFormatterTests.

func parse(t *testing.T, raw string) object {
	t.Helper()
	var out object
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		t.Fatalf("%v in %s", err, raw)
	}
	return out
}

func labels(windows []Window) []string {
	var out []string
	for _, w := range windows {
		out = append(out, w.Label)
	}
	return out
}

func near(a, b float64) bool { return math.Abs(a-b) < 0.01 }

func wantLabels(t *testing.T, windows []Window, want ...string) {
	t.Helper()
	if got := labels(windows); !slices.Equal(got, want) {
		t.Fatalf("labels = %q, want %q", got, want)
	}
}

func TestAMissingValueIsNeverShownAsANumber(t *testing.T) {
	now := time.Now()
	group := cloudCodeGroups(parse(t, `{"groups":[{"displayName":"Claude and GPT","buckets":[{"bucketId":"3p-weekly","displayName":"Weekly Limit"}]}]}`))
	for name, s := range map[string]Snapshot{
		"claude":      {Windows: claudeWindows(parse(t, `{"five_hour":{"resets_at":"2030-01-01T00:00:00Z"}}`))},
		"codex":       {Windows: codexWindows(parse(t, `{"rate_limit":{"primary_window":{"limit_window_seconds":18000}}}`), now)},
		"zai":         {Windows: zaiWindows([]object{parse(t, `{"type":"TOKENS_LIMIT","unit":6,"used":10}`)})},
		"opencode":    {Windows: openCodeGoWindows(parse(t, `{"weekly":{"status":"ok"}}`))},
		"antigravity": {Groups: group},
		"kiro":        parseKiro(parse(t, `{"usageBreakdownList":[{"resourceType":"CREDIT","usageLimit":1000}]}`), now),
		"labs":        {Windows: experientialLabsWindows(parse(t, `{"total_credits":20}`), nil)},
	} {
		if len(s.places()) == 0 {
			t.Errorf("%s: the limit was dropped without a word", name)
		}
		s = s.finish()
		if s.hasLimits() || s.Message == "" {
			t.Errorf("%s: %+v", name, s)
		}
		if _, ok := s.headline(name, now); ok {
			t.Errorf("%s: a headline without a number", name)
		}
	}
}

func TestClaudeWindows(t *testing.T) {
	windows := claudeWindows(parse(t, `{
		"five_hour":{"utilization":12,"resets_at":"2030-01-01T05:00:00.123456+00:00"},
		"seven_day":{"utilization":40,"resets_at":"2030-01-05T00:00:00Z"},
		"limits":[
			{"kind":"session","group":"session","percent":12},
			{"kind":"weekly_all","group":"weekly","percent":40},
			{"kind":"weekly_scoped","group":"weekly","percent":100,"resets_at":"2030-01-05T00:00:00Z","scope":{"model":{"display_name":"Fable"}}},
			{"kind":"weekly_scoped","group":"weekly","scope":{"model":{"display_name":"Next"}}}],
		"extra_usage":{"is_enabled":true,"monthly_limit":5000,"used_credits":600}}`))
	wantLabels(t, windows, "5-hour", "Weekly", "Weekly (Fable)", "Weekly (Next)", "Extra usage")
	s := Snapshot{Windows: windows}.finish()
	if s.Message != "Could not read: Weekly (Next). If this stays, update VibeRouter." {
		t.Fatalf("message = %q", s.Message)
	}
	five, fable, extra := s.Windows[0], s.Windows[2], s.Windows[3]
	if five.ID != "five_hour" || five.Minutes != 300 || five.ResetsAt.IsZero() || fable.UsedPercent != 100 || fable.Minutes != oneWeek {
		t.Fatalf("%+v %+v", five, fable)
	}
	if extra.ID != "extra" || extra.Unit != unitUSD || extra.Used != 6 || extra.Total != 50 || extra.UsedPercent != 12 || !extra.optional() {
		t.Fatalf("extra = %+v", extra)
	}
	if top, _ := s.headline("claude", time.Unix(1_800_000_000, 0)); top.window.Label != "Weekly (Fable)" {
		t.Fatalf("headline = %+v", top)
	}
	full := Snapshot{Windows: claudeWindows(parse(t, `{"five_hour":{"utilization":5},"extra_usage":{"is_enabled":true,"monthly_limit":2000,"used_credits":2000}}`))}.finish()
	if top, _ := full.headline("claude", time.Now()); top.window.ID != "five_hour" {
		t.Fatalf("extra usage set the headline: %+v", top)
	}
	if got := claudeWindows(parse(t, `{"extra_usage":{"is_enabled":false,"monthly_limit":1}}`)); len(got) != 0 {
		t.Fatalf("extra usage that is off: %+v", got)
	}
}

func TestHeadlineTakesTheFullestLimitThatStaysFullLongest(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	s := Snapshot{Windows: []Window{
		{Label: "5-hour", UsedPercent: 100, ResetsAt: now.Add(time.Hour)},
		{Label: "Weekly", UsedPercent: 100, ResetsAt: now.Add(24 * time.Hour)},
		{Label: "Old", UsedPercent: 100, ResetsAt: now.Add(-time.Minute)},
	}}
	if top, _ := s.headline("claude", now); top.window.Label != "Weekly" {
		t.Fatalf("%+v", top)
	}
	if used := s.Windows[2].used(now); used != 0 {
		t.Fatalf("a limit that has reset still shows %v", used)
	}
}

func TestClaudePlans(t *testing.T) {
	for _, c := range []struct{ organization, subscription, tier, want string }{
		{"max", "", "default_claude_max_20x", "Ultra"}, {"max", "", "default_claude_max_5x", "Max"}, {"max", "", "", "Max"},
		{"claude_team", "max", "default_claude_max_5x", "Team Premium"}, {"team", "", "", "Team"}, {"enterprise", "", "default_claude_max_5x", "Enterprise"},
		{"", "pro", "default_claude_pro", "Pro"}, {"", "", "default_claude_max_20x", "Ultra"}, {"", "", "", ""},
	} {
		if got := claudePlan(claudePlanType(c.organization, c.subscription), c.tier).Label; got != c.want {
			t.Errorf("%+v = %q", c, got)
		}
	}
	plan, ok := claudeProfilePlan(parse(t, `{"account":{"has_claude_max":true},"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_20x"}}`))
	if !ok || plan != (Plan{"max", "Ultra"}) {
		t.Fatalf("%+v", plan)
	}
	if _, ok = claudeProfilePlan(nil); ok {
		t.Fatal("a plan without an answer")
	}
}

func TestClaudeSavedResets(t *testing.T) {
	now := time.Date(2026, 12, 28, 7, 0, 0, 0, time.UTC)
	cedar := func(raw string) *claudeInventory { return claudeResets(parse(t, raw), true, nil, true, now) }

	got := cedar(`{"eligible":true,"next_grant_id":"saved","grants":[
		{"id":"spent","resets_left":0},{"id":"paused","resets_left":1,"paused":true},
		{"id":"expired","resets_left":1,"ends_at":"2026-12-28T06:00:00Z"},
		{"id":"saved","resets_left":2,"usable_now":false,"ends_at":"2027-01-04T00:00:00Z"}]}`)
	if got.available != 2 || got.usable || !got.expires.Equal(time.Date(2027, 1, 4, 0, 0, 0, 0, time.UTC)) {
		t.Fatalf("%+v", got)
	}
	blind := cedar(`{"eligible":false,"ineligible_reason":"surface","grants":[]}`)
	if !blind.webOnly || blind.available != 0 {
		t.Fatalf("%+v", blind)
	}
	usable := parse(t, `{"eligible":true,"next_grant_id":"opus55","grants":[{"id":"opus55","resets_left":1,"usable_now":true}]}`)
	session := parse(t, `{"eligible":true,"arm":"reset","available":true}`)
	wall := claudeResets(usable, true, session, true, now)
	if best := preferClaudeInventory(blind, wall); best != wall || best.available != 2 {
		t.Fatalf("%+v", best)
	}
	if best := preferClaudeInventory(blind, cedar(`{"eligible":false,"grants":[]}`)); !best.webOnly {
		t.Fatalf("a reset on claude.ai read as none: %+v", best)
	}
	if claudeResets(nil, false, nil, false, now) != nil || claudeResets(nil, false, parse(t, `{"eligible":false}`), true, now) != nil {
		t.Fatal("a failed read counted as no resets")
	}
}

func TestCodexWindowsAndPlans(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	windows := codexWindows(parse(t, `{"plan_type":"go",
		"rate_limit":{"primary_window":{"used_percent":10,"limit_window_seconds":18000,"reset_at":1800003600},
			"secondary_window":{"used_percent":130,"limit_window_seconds":604800,"reset_after_seconds":60}},
		"code_review_rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":604800}},
		"additional_rate_limits":[{"limit_name":"Spark","rate_limit":{"primary_window":{"used_percent":1,"limit_window_seconds":18000},"secondary_window":{"used_percent":2}}}]}`), now)
	wantLabels(t, windows, "Session (5h)", "Weekly", "Code review", "Spark · Session (5h)", "Spark · Weekly")
	if windows[0].Minutes != 300 || !windows[0].ResetsAt.Equal(now.Add(time.Hour)) || windows[1].UsedPercent != 100 || !windows[1].ResetsAt.Equal(now.Add(time.Minute)) {
		t.Fatalf("%+v", windows)
	}
	// ChatGPT Go's first limit is monthly.
	wantLabels(t, codexWindows(parse(t, `{"rate_limit":{"primary_window":{"used_percent":1,"limit_window_seconds":2592000},"secondary_window":null}}`), now), "Monthly")

	seat := membership{id: "ws", plan: "self_serve_business", name: "Acme", structure: "workspace"}
	if plan := chatGPTPlan(seat.structure, seat.name, "go", seat.plan, "go"); plan != "team" || chatGPTTitle(plan, seat) != "ChatGPT Business · Acme" {
		t.Fatalf("plan = %q, %q", plan, chatGPTTitle(plan, seat))
	}
	for raw, want := range map[string]string{"go": "ChatGPT Go", "chatgpt_pro": "ChatGPT Pro 200", "pro-5x": "ChatGPT Pro 100", "promax": "ChatGPT Pro 500",
		"team": "ChatGPT Business", "self_serve_business_prolite": "ChatGPT Business Premium", "business": "ChatGPT Enterprise",
		"education": "ChatGPT Edu", "edu_plus": "ChatGPT Edu Plus", "something_new": capitalize("something_new"), "": ""} {
		if got := CodexPlan(raw).Label; got != want {
			t.Errorf("%q = %q, want %q", raw, got, want)
		}
	}
	resets := countResets(codexResetCredits(parse(t, `{"credits":[
		{"id":"a","status":"available","expires_at":"2027-01-20T00:00:00Z"},{"id":"b","status":"available","expires_at":"2027-01-01T00:00:00Z"},
		{"id":"c","status":"redeemed","expires_at":"2027-01-20T00:00:00Z"}]}`), now))
	if resets.Available != 1 || resets.NextExpiresAt.Day() != 20 {
		t.Fatalf("%+v", resets)
	}
}

const antigravitySummary = `{"groups":[
	{"displayName":"Gemini Models","description":"Models within this group: Gemini Flash, Gemini Pro","buckets":[
		{"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining","window":"weekly","resetTime":"2099-01-01T00:00:00Z","remainingFraction":0.8},
		{"bucketId":"gemini-5h","displayName":"Five Hour Limit","window":"5h","resetTime":"2099-01-01T00:00:00Z","remainingFraction":0.5}]},
	{"displayName":"Claude and GPT models","buckets":[
		{"bucketId":"3p-weekly","window":"weekly","resetTime":"2099-01-01T00:00:00Z","remainingFraction":0.49},
		{"bucketId":"3p-5h","window":"5h","resetTime":"2099-01-01T00:00:00Z","remainingFraction":0}]},
	{"displayName":"Gemini 4 Argon","description":"For paid Pro plans, Argon quota is separate. Higher Argon quota is available on Ultra plans.","buckets":[
		{"bucketId":"gemini-argon-wtu-weekly","displayName":"Gemini 4 Argon Weekly Limit","window":"weekly","resetTime":"2099-01-01T00:00:00Z","remainingFraction":0}]}]}`

func TestCloudCodeGroups(t *testing.T) {
	s := Snapshot{Groups: cloudCodeGroups(parse(t, antigravitySummary))}.finish()
	if len(s.Groups) != 3 {
		t.Fatalf("%+v", s.Groups)
	}
	wantLabels(t, s.Groups[0].Windows, "Gemini · Five Hour Limit", "Gemini · Weekly Limit")
	wantLabels(t, s.Groups[2].Windows, "Argon · Weekly Limit")
	if s.Groups[2].Subtitle != "For paid Pro plans, Argon quota is separate." || !s.Groups[2].Windows[0].optional() || s.Groups[0].Windows[0].optional() {
		t.Fatalf("%+v", s.Groups[2])
	}
	// Gemini's weekly limit stands for the account, not the used-up Claude pool and not Argon.
	top, _ := s.headline("antigravity", time.Now())
	if top.group != "gemini_models" || !near(top.window.UsedPercent, 20) {
		t.Fatalf("headline = %+v", top)
	}
	if top, _ = s.headline("codex", time.Now()); top.window.UsedPercent != 100 {
		t.Fatalf("one pool must take the fullest: %+v", top)
	}
}

func TestCloudCodeValues(t *testing.T) {
	for left, want := range map[string]float64{"0.94835293": 5.164707, "1": 0, "0": 100, "95": 5, `"0.5"`: 50} {
		if used, ok := cloudCodeUsed(parse(t, `{"remainingFraction":`+left+`}`)); !ok || !near(used, want) {
			t.Errorf("%s left = %v used", left, used)
		}
	}
	detail := parse(t, `{"buckets":[
		{"modelId":"gemini-2.5-flash","remainingFraction":0.9,"resetTime":"2026-07-10T05:28:56Z"},
		{"modelId":"gemini-3-flash-preview","remainingFraction":0.2,"resetTime":"2026-07-10T05:28:56Z"},
		{"modelId":"gemini-2.5-pro","remainingFraction":0.25,"resetTime":"2026-07-10T05:28:56Z"},
		{"modelId":"claude-opus-4-6-thinking","remainingFraction":0.5},{"modelId":"claude-sonnet-4-5","remainingFraction":0.9},
		{"modelId":"gemini-3-pro-preview","remainingFraction":0,"resetTime":"1970-01-01T00:00:00Z"}]}`)
	windows := cloudCodeModels(detail)
	wantLabels(t, windows, "Claude Opus", "Claude Sonnet", "Gemini Pro", "Gemini Flash")
	if !near(windows[3].UsedPercent, 80) || !near(windows[2].UsedPercent, 75) {
		t.Fatalf("%+v", windows)
	}
	group, ok := googleWeekly(detail)
	if !ok || !near(group.Windows[0].UsedPercent, 80) || group.Windows[0].Minutes != oneWeek {
		t.Fatalf("%+v", group)
	}
	pro := cloudCodePlan(parse(t, `{"currentTier":{"id":"free-tier","name":"Antigravity"},"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro","availableCredits":[{"creditType":"GOOGLE_ONE_AI"}]}}`))
	starter := cloudCodePlan(parse(t, `{"currentTier":{"id":"free-tier","name":"Antigravity"},"paidTier":{"id":"free-tier","name":"Antigravity Starter Quota"}}`))
	if pro != (Plan{"g1-pro-tier", "Google AI Pro · One AI credits"}) || starter != (Plan{"free-tier", "Starter"}) || cloudCodePlan(nil) != (Plan{}) {
		t.Fatalf("%+v %+v", pro, starter)
	}
}

func TestKiroCredits(t *testing.T) {
	now := time.Unix(1_790_000_000, 0)
	limits := func(title string, used, plan, over, overCap float64, status, trial string) object {
		data, _ := json.Marshal(object{
			"subscriptionInfo": object{"subscriptionTitle": title}, "overageConfiguration": object{"overageStatus": status},
			"nextDateReset": 1_790_812_800, "userInfo": object{"userId": "user-a", "email": "member@example.test"},
			"usageBreakdownList": []object{{"resourceType": "CREDIT", "currentUsageWithPrecision": used, "usageLimitWithPrecision": plan,
				"currentOveragesWithPrecision": over, "overageCapWithPrecision": overCap, "overageCharges": 314.24, "freeTrialInfo": json.RawMessage(trial)}},
		})
		return parse(t, string(data))
	}
	free := parseKiro(limits("KIRO FREE", 7909.89, 50, 7856.07, 10000, "DISABLED", "null"), now)
	if free.Plan != (Plan{"Kiro Free", "Kiro Free + overage"}) || len(free.Windows) != 2 {
		t.Fatalf("%+v", free)
	}
	if w := free.Windows[0]; w.Label != "Kiro Free credits" || w.Total != 7909.89 || w.UsedPercent != 100 || !w.ResetsAt.Equal(time.Unix(1_790_812_800, 0)) {
		t.Fatalf("%+v", w)
	}
	if w := free.Windows[1]; w.Total != 7856.07 || w.Note != "$314.24 billed, overage now disabled" {
		t.Fatalf("%+v", w)
	}
	if on := parseKiro(limits("KIRO FREE", 7909.89, 50, 7856.07, 10000, "ENABLED", "null"), now); on.Windows[0].Total != 10050 {
		t.Fatalf("%+v", on.Windows)
	}
	if power := parseKiro(limits("KIRO POWER", 0.02, 10000, 0, 10000, "DISABLED", "null"), now); len(power.Windows) != 1 || power.Windows[0].Total != 10000 || power.Plan.Label != "Kiro Power" {
		t.Fatalf("%+v", power)
	}
	trial := parseKiro(limits("KIRO FREE", 10, 50, 0, 0, "DISABLED", `{"usageLimitWithPrecision":500,"currentUsageWithPrecision":125,"daysRemaining":10}`), now)
	if bonus := trial.Windows[len(trial.Windows)-1]; bonus.Label != "Bonus" || bonus.Total != 500 || bonus.Used != 125 || !bonus.ResetsAt.Equal(now.Add(240*time.Hour)) {
		t.Fatalf("%+v", bonus)
	}
	if who := kiroIdentity(limits("", 0, 0, 0, 0, "", "null")); who != (KiroIdentity{"user-a", "member@example.test"}) {
		t.Fatalf("%+v", who)
	}
}

func TestGrokBilling(t *testing.T) {
	const message = "0a5c0d0000924212001a00220c0890e3bbd40610f8caa8da032a0c0890d8e0d40610f8caa8da033a07080215000092423a0208043a020805421e0802120c0890e3bbd40610f8caa8da031a0c0890d8e0d40610f8caa8da0358016200680"
	body, err := hex.DecodeString("000000005e" + message + "1800000000f677270632d7374617475733a300d0a")
	if err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1_788_000_000, 0)
	w, ok := grokWindow(body, now)
	if !ok || !near(w.UsedPercent, 73) || w.Label != "Weekly" || w.ResetsAt.Unix() != 1_788_357_648 {
		t.Fatalf("%+v %v", w, ok)
	}
	cut, _ := hex.DecodeString("000000005e" + message + "1ffffff")
	if _, ok = grokWindow(cut, now); !ok {
		t.Fatal("a cut-off second frame dropped the usage")
	}
	if _, ok = grokWindow(nil, now); ok {
		t.Fatal("an empty answer became a number")
	}
	if got := grpcStatus(reply{body: append([]byte{0x80, 0, 0, 0, 15}, "grpc-status:16\n"...)}); got != 16 {
		t.Fatalf("status = %d", got)
	}
}

func protoText(field uint64, value []byte) []byte {
	key := field<<3 | 2
	out := []byte{byte(key)}
	if key > 0x7f {
		out = []byte{byte(key) | 0x80, byte(key >> 7)}
	}
	return append(append(out, byte(len(value))), value...)
}

func TestGrokSavedResets(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	stamp := func(at time.Time) []byte {
		out, v := []byte{0x08}, uint64(at.Unix())
		for ; v > 0x7f; v >>= 7 {
			out = append(out, byte(v)|0x80)
		}
		return append(out, byte(v))
	}
	token := func(until time.Time) []byte {
		return protoText(10, append(protoText(10, []byte("synthetic-id")), protoText(30, stamp(until))...))
	}
	message := append(token(now.Add(480*time.Hour)), token(now.Add(-24*time.Hour))...)
	got := countResets(grokResets(append([]byte{0, 0, 0, 0, byte(len(message))}, message...), now))
	if got.Available != 1 || !got.NextExpiresAt.Equal(now.Add(480*time.Hour)) {
		t.Fatalf("%+v", got)
	}
	if empty := grokResets(emptyMessage, now); len(empty) != 0 {
		t.Fatalf("%+v", empty)
	}
}

func TestKeyProviders(t *testing.T) {
	root := parse(t, `{"limits":[{"type":"TIME_LIMIT","unit":5,"number":1,"percentage":12.3,"nextResetTime":1785058522971},
		{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":40.5},{"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":52.0,"nextResetTime":1783676122965}]}`)
	zai := zaiWindows(children(root, "limits"))
	wantLabels(t, zai, "5-hour", "Weekly", "MCP (monthly)")
	if zai[0].UsedPercent != 40.5 || zai[1].ResetsAt.Unix() != 1783676122 {
		t.Fatalf("%+v", zai)
	}
	open := openCodeGoWindows(parse(t, `{"rolling":{"status":"ok","percent":0,"resetsAt":"2026-08-30T01:04:17.875Z"},
		"weekly":{"status":"ok","percent":19,"resetsAt":"2026-08-31T00:00:00.875Z"},"monthly":{"status":"rate-limited","percent":42}}`))
	wantLabels(t, open, "5-hour", "Weekly", "Monthly")
	if open[1].UsedPercent != 19 || open[2].UsedPercent != 100 || open[1].ResetsAt.IsZero() {
		t.Fatalf("%+v", open)
	}
	labs := experientialLabsWindows(parse(t, `{"total_credits":40.0,"total_usage":0.023772532}`),
		parse(t, `{"usage_daily":0.5,"usage_weekly":1.25,"usage_monthly":0.004,"limit":2.0,"limit_remaining":1.5}`))
	wantLabels(t, labs, "Credits", "Daily key limit")
	if labs[0].Note != "Spent $0.50 today · $1.25 this week · <$0.01 this month" || !near(labs[1].UsedPercent, 25) || labs[1].Used != 0.5 {
		t.Fatalf("%+v", labs)
	}
	if got := experientialLabsWindows(parse(t, `{"total_credits":40,"total_usage":1}`), parse(t, `{"limit":null}`)); len(got) != 1 {
		t.Fatalf("%+v", got)
	}
}

func TestReaderForNeverSendsAKeyToAnotherCompany(t *testing.T) {
	for _, c := range []struct {
		provider, base string
		key            bool
		want           string
	}{
		{"claude", "", false, "claude"}, {"gemini", "", false, "gemini-cli"}, {"kimi", "", false, ""}, {"claude", "", true, ""},
		{"my-glm", "https://api.z.ai/api/coding/paas/v4", true, "zai"}, {"zai", "https://proxy.example.com/v1", true, ""},
		{"zai", "https://api.z.ai.example.com", true, ""}, {"opencode-go", "https://opencode.ai/zen/go/v1", true, "opencode-go"},
	} {
		if got := ReaderFor(c.provider, c.base, c.key); got != c.want {
			t.Errorf("%+v = %q", c, got)
		}
	}
}
