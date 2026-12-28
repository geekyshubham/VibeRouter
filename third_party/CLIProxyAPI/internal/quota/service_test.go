package quota

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

const (
	secretToken  = "synthetic-access-token-0123456789abcdef"
	weeklyClaude = `{"five_hour":{"utilization":49,"resets_at":"2099-01-01T00:00:00Z"},"seven_day":{"utilization":10}}`
)

// fake stands in for every provider: requests go to a local server whatever their host, which
// the handler sees in X-Test-Host.
type fake struct {
	base *url.URL
}

func (f fake) RoundTrip(req *http.Request) (*http.Response, error) {
	copied := req.Clone(req.Context())
	copied.Header.Set("X-Test-Host", req.URL.Host)
	copied.URL.Scheme, copied.URL.Host = f.base.Scheme, f.base.Host
	return http.DefaultTransport.RoundTrip(copied)
}

type fixture struct {
	*Service
	mu       sync.Mutex
	now      time.Time
	accounts []Account
	token    map[string]string
	renew    func(id string) error
	renewals atomic.Int32
}

func (f *fixture) pass(d time.Duration) { f.mu.Lock(); f.now = f.now.Add(d); f.mu.Unlock() }

func (f *fixture) setAccounts(all ...Account) { f.mu.Lock(); f.accounts = all; f.mu.Unlock() }

func newFixture(t *testing.T, dir string, handler http.HandlerFunc, accounts ...Account) *fixture {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	base, _ := url.Parse(server.URL)
	f := &fixture{now: testNow, accounts: accounts, token: map[string]string{}, renew: func(string) error { return ErrCannotRenew }}
	f.Service = New(Options{
		Dir:       dir,
		Accounts:  func() []Account { f.mu.Lock(); defer f.mu.Unlock(); return append([]Account(nil), f.accounts...) },
		Transport: func(string) http.RoundTripper { return fake{base} },
		Interval:  func() time.Duration { return 5 * time.Minute },
		Now:       func() time.Time { f.mu.Lock(); defer f.mu.Unlock(); return f.now },
		Renew:     func(_ context.Context, id string) error { f.renewals.Add(1); return f.renew(id) },
		Token: func(_ context.Context, id string) (string, error) {
			f.mu.Lock()
			defer f.mu.Unlock()
			if token := f.token[id]; token != "" {
				return token, nil
			}
			return secretToken, nil
		},
	})
	t.Cleanup(f.Close)
	return f
}

// check runs every check that is due and returns the first account.
func (f *fixture) check(asked bool) AccountReport {
	f.checkDue(func(Account) bool { return asked })
	f.checks.Wait()
	return f.Report().Accounts[0]
}

func account(provider string) Account {
	return Account{ID: provider + ".json", Index: provider + "-index", Name: provider + ".json", Provider: provider,
		Reader: ReaderFor(provider, "", false), Identity: "one", Session: "s1", Metadata: map[string]any{}}
}

func TestSlowDownKeepsTheLastLimitsAndWaitsLonger(t *testing.T) {
	var calls atomic.Int32
	var status atomic.Int32
	status.Store(200)
	retry := "900"
	f := newFixture(t, "", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/oauth/usage" || r.URL.RawQuery != "" {
			w.WriteHeader(404)
			return
		}
		calls.Add(1)
		if status.Load() == 429 {
			w.Header().Set("Retry-After", retry)
			w.WriteHeader(429)
			return
		}
		fmt.Fprint(w, weeklyClaude)
	}, account("claude"))

	if got := f.check(false); got.State != "ok" || got.Headline.WindowID != "five_hour" || got.Windows[0].UsedPercent != 49 {
		t.Fatalf("%+v", got)
	}
	f.pass(299 * time.Second)
	if f.check(true); calls.Load() != 1 {
		t.Fatal("Claude was asked again within 5 minutes")
	}
	status.Store(429)
	f.pass(time.Second)
	got := f.check(false)
	if got.State != "stale" || len(got.Windows) != 2 || !got.CheckedAt.Equal(testNow) || !strings.Contains(got.Message, "check less often") {
		t.Fatalf("%+v", got)
	}
	if want := testNow.Add(20 * time.Minute); !got.NextCheckAt.Equal(want) {
		t.Fatalf("next check at %v, want %v (Retry-After)", got.NextCheckAt, want)
	}
	f.pass(899 * time.Second)
	if f.check(true); calls.Load() != 2 {
		t.Fatal("Retry-After was not honored")
	}
	retry = "0"
	for step, wait := range []time.Duration{10, 20, 40, 80, 80} { // the second slow-down in a row and on
		f.pass(24 * time.Hour)
		got = f.check(false)
		f.mu.Lock()
		next := got.NextCheckAt.Sub(f.now)
		f.mu.Unlock()
		if next != wait*time.Minute {
			t.Fatalf("slow-down %d waits %v, want %v minutes", step+2, next, int(wait))
		}
	}
	status.Store(200)
	f.pass(2 * time.Hour)
	if got = f.check(false); got.State != "ok" || got.Message != "" {
		t.Fatalf("%+v", got)
	}
}

func TestRetryAfterFormats(t *testing.T) {
	for header, want := range map[string]time.Duration{
		" 900 ": 900 * time.Second, "-1": 0, "nan": 0, "garbage": 0, "": 0, "1e300": maxRetryAfter,
		testNow.Add(10 * time.Minute).Format(http.TimeFormat): 10 * time.Minute,
	} {
		if got := retryDelay(header, testNow); got != want {
			t.Errorf("%q = %v, want %v", header, got, want)
		}
	}
}

func TestSlowDownStopsTheRestOfTheCheck(t *testing.T) {
	var calls atomic.Int32
	f := newFixture(t, "", func(w http.ResponseWriter, _ *http.Request) { calls.Add(1); w.WriteHeader(429) }, account("codex"))
	if got := f.check(true); got.State != "error" || calls.Load() != 1 || len(got.Windows) != 0 {
		t.Fatalf("%d calls, %+v", calls.Load(), got)
	}
}

func TestARefusedSideRequestKeepsTheFreshLimits(t *testing.T) {
	f := newFixture(t, "", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/oauth/usage" && r.URL.RawQuery == "" {
			fmt.Fprint(w, weeklyClaude)
			return
		}
		w.WriteHeader(429)
	}, account("claude"))
	if got := f.check(true); got.State != "ok" || len(got.Windows) != 2 || got.SavedResets != nil {
		t.Fatalf("%+v", got)
	}
}

func TestARefusedTokenIsRenewedOnce(t *testing.T) {
	var renewed atomic.Bool
	f := newFixture(t, "", func(w http.ResponseWriter, _ *http.Request) {
		if !renewed.Load() {
			w.WriteHeader(401)
			return
		}
		fmt.Fprint(w, weeklyClaude)
	}, account("claude"))
	f.renew = func(string) error { renewed.Store(true); return nil }
	if got := f.check(true); got.State != "ok" || f.renewals.Load() != 1 {
		t.Fatalf("%d renewals, %+v", f.renewals.Load(), got)
	}

	// The provider refuses the new token too.
	f = newFixture(t, "", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(401) }, account("claude"))
	f.renew = func(string) error { return nil }
	for range 3 {
		if got := f.check(true); got.State != "needs_sign_in" || got.Message == "" {
			t.Fatalf("%+v", got)
		}
		f.pass(time.Hour)
	}
	if f.renewals.Load() != 1 {
		t.Fatalf("the same sign-in was renewed %d times", f.renewals.Load())
	}
	// Signing in again changes the session and is checked at once.
	again := account("claude")
	again.Session = "s2"
	f.setAccounts(again)
	f.pass(-59 * time.Minute)
	if f.check(false); f.renewals.Load() != 2 {
		t.Fatal("the new sign-in was not checked")
	}
}

func TestASignInAnotherProgramRenewsIsOnlyStale(t *testing.T) {
	var refuse atomic.Bool
	a := account("claude")
	a.RenewedElsewhere = true
	f := newFixture(t, "", func(w http.ResponseWriter, _ *http.Request) {
		if refuse.Load() {
			w.WriteHeader(401)
			return
		}
		fmt.Fprint(w, weeklyClaude)
	}, a)
	f.check(true)
	refuse.Store(true)
	f.pass(10 * time.Minute)
	if got := f.check(true); got.State != "stale" || len(got.Windows) != 2 {
		t.Fatalf("%+v", got)
	}
}

func TestFailuresKeepTheLastLimitsAndSurviveARestart(t *testing.T) {
	dir := t.TempDir()
	var down atomic.Bool
	handler := func(w http.ResponseWriter, r *http.Request) {
		if down.Load() {
			w.WriteHeader(500)
			_, _ = w.Write([]byte("upstream-secret-body"))
			return
		}
		if r.URL.Path == "/api/oauth/profile" {
			fmt.Fprint(w, `{"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_20x"}}`)
			return
		}
		fmt.Fprint(w, weeklyClaude)
	}
	f := newFixture(t, dir, handler, account("claude"))
	f.check(true)
	f.Close()
	for _, name := range []string{valuesFile, historyFile} {
		info, err := os.Stat(filepath.Join(dir, name))
		if err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("%s: %v %v", name, info, err)
		}
		if data, _ := os.ReadFile(filepath.Join(dir, name)); strings.Contains(string(data), secretToken) {
			t.Fatalf("%s holds a token", name)
		}
	}

	f = newFixture(t, dir, handler, account("claude"))
	if got := f.Report().Accounts[0]; got.State != "ok" || got.Plan.Label != "Max 20x" || got.NextCheckAt.Sub(testNow) != 5*time.Minute {
		t.Fatalf("a restart must not lose or repeat the check: %+v", got)
	}
	down.Store(true)
	f.pass(10 * time.Minute)
	got := f.check(false)
	if got.State != "stale" || got.Windows[0].UsedPercent != 49 || !got.CheckedAt.Equal(testNow) || strings.Contains(got.Message, "upstream") {
		t.Fatalf("%+v", got)
	}
	f.Close()

	// Long after, the numbers are old until the next check.
	f = newFixture(t, dir, handler, account("claude"))
	f.pass(3 * time.Hour)
	if got := f.Report().Accounts[0]; got.State != "stale" {
		t.Fatalf("%+v", got)
	}
	// Another person's sign-in in the same file starts empty.
	other := account("claude")
	other.Identity = "two"
	f.setAccounts(other)
	if got := f.Report().Accounts[0]; got.State != "checking" || len(got.Windows) != 0 || got.Plan != nil {
		t.Fatalf("%+v", got)
	}
}

func TestReportAnswersWhileAProviderHangs(t *testing.T) {
	release := make(chan struct{})
	defer close(release)
	var running, most atomic.Int32
	var accounts []Account
	for i := range 9 {
		a := account("claude")
		a.ID, a.Name, a.Index = fmt.Sprint(i), fmt.Sprint(i), fmt.Sprint(i)
		accounts = append(accounts, a)
	}
	f := newFixture(t, "", func(_ http.ResponseWriter, r *http.Request) {
		if n := running.Add(1); n > most.Load() {
			most.Store(n)
		}
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}, accounts...)
	f.Refresh("")
	f.Refresh("")
	for deadline := time.Now().Add(5 * time.Second); running.Load() < maxConcurrentChecks && time.Now().Before(deadline); {
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond) // would let a fifth check show up
	started := time.Now()
	got := f.Report()
	if took := time.Since(started); took > 200*time.Millisecond {
		t.Fatalf("the report took %v", took)
	}
	if !got.Checking || got.Accounts[0].State != "checking" || most.Load() != maxConcurrentChecks {
		t.Fatalf("%d at once, %+v", most.Load(), got)
	}
}

func TestStatesWithoutACheck(t *testing.T) {
	off := account("claude")
	off.Off = true
	f := newFixture(t, "", func(http.ResponseWriter, *http.Request) { t.Error("nothing should be asked") }, off, account("kimi"))
	f.check(true)
	got := f.Report().Accounts
	if got[0].State != "off" || got[1].State != "unsupported" || got[1].NextCheckAt != nil {
		t.Fatalf("%+v", got)
	}
	if f.Refresh("nobody") || !f.Refresh("kimi-index") {
		t.Fatal("Refresh must know its accounts")
	}
	data, _ := json.Marshal(f.Report())
	if strings.Contains(string(data), `"windows":null`) || strings.Contains(string(data), `"groups":null`) {
		t.Fatalf("a list is null: %s", data)
	}
}

func TestChecksOnlyRunWhileSomeoneLooksUnlessInBackground(t *testing.T) {
	for _, background := range []bool{true, false} {
		synctest.Test(t, func(t *testing.T) {
			var calls atomic.Int32
			s := New(Options{
				Accounts:   func() []Account { return []Account{account("claude")} },
				Token:      func(context.Context, string) (string, error) { calls.Add(1); return "", errors.New("offline") },
				Transport:  func(string) http.RoundTripper { return nil },
				Interval:   func() time.Duration { return 5 * time.Minute },
				Background: background,
			})
			s.Start()
			time.Sleep(time.Hour)
			if got := calls.Load(); (got > 0) != background {
				t.Fatalf("background %v: %d checks with nobody looking", background, got)
			}
			before := calls.Load()
			s.Report()
			synctest.Wait()
			if !background && calls.Load() != before+1 {
				t.Fatalf("opening the console did not start a check")
			}
			time.Sleep(time.Hour)
			if got := calls.Load(); !background && got > before+1 {
				t.Fatalf("%d checks after the console was closed", got)
			}
			s.Close()
		})
	}
}

func TestEveryProviderIsAskedAtItsOwnHostWithItsOwnToken(t *testing.T) {
	jwt := "h." + "eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoid3NfMSIsImNoYXRncHRfcGxhbl90eXBlIjoiZ28ifX0" + ".s"
	answers := map[string]string{
		"chatgpt.com/backend-api/wham/usage":                                    `{"plan_type":"team","rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":18000}}}`,
		"chatgpt.com/backend-api/wham/accounts/check":                           `{"accounts":[{"account":{"id":"ws_1","plan_type":"business","name":"Acme","structure":"workspace"}}]}`,
		"chatgpt.com/backend-api/wham/rate-limit-reset-credits":                 `{"credits":[{"id":"a","status":"available"}]}`,
		"codewhisperer.eu-west-1.amazonaws.com/":                                `{"subscriptionInfo":{"subscriptionTitle":"KIRO PRO"},"usageBreakdownList":[{"resourceType":"CREDIT","currentUsage":100,"usageLimit":1000}]}`,
		"daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary": antigravitySummary,
		"daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist":           `{"currentTier":{"id":"free-tier"}}`,
	}
	codex, kiro, antigravity := account("codex"), account("kiro"), account("antigravity")
	kiro.Metadata = map[string]any{"region": "eu-west-1", "profile_arn": "arn:aws:codewhisperer:eu-west-1:1:profile/A+B"}
	antigravity.Metadata = map[string]any{"project_id": "p-1"}
	f := newFixture(t, "", func(w http.ResponseWriter, r *http.Request) {
		want := map[string]string{"chatgpt.com": jwt, "codewhisperer.eu-west-1.amazonaws.com": secretToken, "daily-cloudcode-pa.googleapis.com": "google"}
		host := r.Header.Get("X-Test-Host")
		if r.Header.Get("Authorization") != "Bearer "+want[host] {
			t.Errorf("%s got another account's token", host)
		}
		if host == "chatgpt.com" && r.URL.Path == "/backend-api/wham/usage" && r.Header.Get("ChatGPT-Account-Id") != "ws_1" {
			t.Error("the workspace is missing")
		}
		if strings.HasPrefix(host, "codewhisperer") && (r.URL.Query().Get("profileArn") != "arn:aws:codewhisperer:eu-west-1:1:profile/A+B" || r.Header.Get("X-Amz-Target") == "") {
			t.Error("the Kiro request is wrong")
		}
		if answer := answers[host+r.URL.Path]; answer != "" {
			fmt.Fprint(w, answer)
			return
		}
		w.WriteHeader(404)
	}, codex, kiro, antigravity)
	f.token["codex.json"], f.token["antigravity.json"] = jwt, "google"
	f.check(true)
	got := f.Report().Accounts // antigravity, codex, kiro
	if got[0].Headline.GroupID != "gemini_models" || len(got[0].Groups) != 3 || got[0].Plan.Label != "Free" {
		t.Errorf("antigravity = %+v", got[0])
	}
	if got[1].Plan.Label != "ChatGPT Business · Acme" || got[1].SavedResets.Available != 1 || *got[1].Windows[0].PeriodMinutes != 300 {
		t.Errorf("codex = %+v", got[1])
	}
	if w := got[2].Windows[0]; w.Unit != "credits" || *w.Used != 100 || *w.Total != 1000 || w.UsedPercent != 10 {
		t.Errorf("kiro = %+v", got[2])
	}
	data, _ := json.Marshal([]any{f.Report(), f.Forecast()})
	for _, secret := range []string{jwt, secretToken, "arn:aws"} {
		if strings.Contains(string(data), secret) {
			t.Errorf("a credential is in the answer")
		}
	}
}

func TestAKiroRegionCannotChangeTheHost(t *testing.T) {
	evil := account("kiro")
	evil.Metadata = map[string]any{"region": "us-east-1.evil.example/"}
	f := newFixture(t, "", func(http.ResponseWriter, *http.Request) { t.Error("the token was sent") }, evil)
	if got := f.check(true); got.State != "needs_sign_in" {
		t.Fatalf("%+v", got)
	}
}

func TestForecastAddsAccountsUp(t *testing.T) {
	var used atomic.Int32
	used.Store(40)
	one, two, ended := account("claude"), account("claude"), account("claude")
	two.ID, two.Name = "two", "two"
	ended.ID, ended.Name = "ended", "ended"
	f := newFixture(t, "", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer ended" {
			w.WriteHeader(401)
			return
		}
		fmt.Fprintf(w, `{"five_hour":{"utilization":20,"resets_at":%q},"seven_day":{"utilization":%d,"resets_at":%q}}`,
			testNow.Add(4*time.Hour).Format(time.RFC3339), used.Load(), testNow.Add(100*time.Hour).Format(time.RFC3339))
	}, one, two, ended)
	f.token["ended"] = "ended"
	f.check(true)
	first := f.Forecast().Providers
	if len(first) != 1 || first[0].Accounts != 2 || first[0].NotCounted["needs_sign_in"] != 1 {
		t.Fatalf("%+v", first)
	}
	if first[0].Long.PacePercentPerHour != nil || first[0].Long.EmptyAt != nil || first[0].Long.Projection == nil {
		t.Fatalf("a pace without readings: %+v", first[0].Long)
	}
	for range 6 {
		f.pass(10 * time.Minute)
		used.Add(2)
		f.check(false)
	}
	got := f.Forecast().Providers[0]
	if got.Short.Title != "5-hour" || got.Short.LeftPercent != 80 || got.Short.NextReset.LeftAfter != 100 {
		t.Fatalf("short = %+v", got.Short)
	}
	if got.Long.Title != "Weekly" || got.Long.LeftPercent != 48 || !near(*got.Long.PacePercentPerHour, 12) {
		t.Fatalf("long = %+v, pace %v", got.Long, *got.Long.PacePercentPerHour)
	}
	if at := got.Long.EmptyAt.Sub(testNow.Add(time.Hour)); !near(at.Hours(), 4) || len(got.Long.History) < 6 || len(got.Long.Projection) < 100 {
		t.Fatalf("empty in %v, %d and %d points", at, len(got.Long.History), len(got.Long.Projection))
	}
	if report := f.Report().Accounts[1]; report.Name != "ended" && report.Windows[1].RunsOutAt != nil {
		t.Fatal("an hour of readings is too little for a weekly limit")
	}
}
