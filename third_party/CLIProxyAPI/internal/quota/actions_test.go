package quota

import (
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// codexLimits answers a usage check with a 5-hour and a weekly limit.
func codexLimits(five, week float64, resets time.Time) string {
	return fmt.Sprintf(`{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":%v,"limit_window_seconds":18000,"reset_at":%d},
		"secondary_window":{"used_percent":%v,"limit_window_seconds":604800,"reset_at":%d}}}`, five, resets.Unix(), week, testNow.Add(90*time.Hour).Unix())
}

type codexServer struct {
	usage  atomic.Value // string
	answer atomic.Value // func(http.ResponseWriter)
	starts atomic.Int32
}

func newCodexServer(usage string) *codexServer {
	s := &codexServer{}
	s.usage.Store(usage)
	s.answer.Store(func(w http.ResponseWriter) { fmt.Fprint(w, "data: {\"type\":\"response.completed\"}\n\n") })
	return s
}

func (s *codexServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/backend-api/wham/usage":
		fmt.Fprint(w, s.usage.Load())
	case "/backend-api/codex/responses":
		s.starts.Add(1)
		s.answer.Load().(func(http.ResponseWriter))(w)
	default:
		w.WriteHeader(404)
	}
}

func (f *fixture) at() time.Time { f.mu.Lock(); defer f.mu.Unlock(); return f.now }

func TestStartingALimit(t *testing.T) {
	server := newCodexServer(codexLimits(0, 10, testNow.Add(5*time.Hour)))
	f := newFixture(t, "", server.ServeHTTP, account("codex"), account("claude"), account("kiro"))
	if got := f.check(true).Start; got != nil {
		t.Fatalf("Claude has no start: %+v", got)
	}
	find := func() AccountReport {
		for _, one := range f.Report().Accounts {
			if one.Provider == "codex" {
				return one
			}
		}
		t.Fatal("no codex account")
		return AccountReport{}
	}
	if got := find().Start; got == nil || !got.CanStart || got.AutoAt != nil || got.Last != nil {
		t.Fatalf("an unused limit must be startable: %+v", got)
	}
	for _, index := range []string{"claude-index", "kiro-index", "nobody"} {
		if _, err := f.StartLimit(index); err == nil {
			t.Fatalf("%s was started", index)
		}
	}
	message, err := f.StartLimit("codex-index")
	f.checks.Wait()
	if err != nil || server.starts.Load() != 1 || !strings.Contains(message, "is counting") {
		t.Fatalf("%q, %v, %d requests", message, err, server.starts.Load())
	}
	// The provider still says 0%, but the limit counts from now.
	if got := find().Start; got.CanStart || !got.Last.OK || got.Last.Auto {
		t.Fatalf("%+v", got)
	}
	if _, err = f.StartLimit("codex-index"); err == nil || server.starts.Load() != 1 {
		t.Fatal("a running limit was started again")
	}

	// A check some minutes later shows a reset time that stayed, or one that moved along.
	f.pass(10 * time.Minute)
	server.usage.Store(codexLimits(0, 10, testNow.Add(5*time.Hour)))
	f.check(true)
	if got := find().Start; got.CanStart || !got.Last.OK {
		t.Fatalf("it counts: %+v", got)
	}
	f.pass(10 * time.Minute)
	server.usage.Store(codexLimits(0, 10, f.at().Add(5*time.Hour)))
	f.check(true)
	if got := find().Start; !got.CanStart || got.Last.OK || !strings.Contains(got.Last.Message, "did not start counting") {
		t.Fatalf("it does not count: %+v", got)
	}
}

func TestStartFailures(t *testing.T) {
	refuse := func(status int, body string) func(http.ResponseWriter) {
		return func(w http.ResponseWriter) { w.WriteHeader(status); fmt.Fprint(w, body) }
	}
	for name, c := range map[string]struct {
		answer func(http.ResponseWriter)
		text   string
		calls  int32
	}{
		"at a limit":  {refuse(429, `{"error":{"type":"usage_limit_reached","resets_in_seconds":7200}}`), "resets in about 2 h", 1},
		"slow down":   {refuse(429, "upstream-secret"), "refused the request for now", 1},
		"stream":      {refuse(200, `data: {"type":"response.failed","response":{"error":{"code":"rate_limit_exceeded","resets_in_seconds":60}}}`), "1 min", 1},
		"other model": {refuse(400, `upstream-secret`), "did not accept", 3},
		"down":        {refuse(502, `upstream-secret`), "did not accept", 1},
		"signed out":  {refuse(401, `upstream-secret`), "Sign in again", 1},
	} {
		t.Run(name, func(t *testing.T) {
			server := newCodexServer(codexLimits(0, 10, testNow.Add(5*time.Hour)))
			server.answer.Store(c.answer)
			f := newFixture(t, "", server.ServeHTTP, account("codex"))
			f.check(true)
			_, err := f.StartLimit("codex-index")
			if err == nil || !strings.Contains(err.Error(), c.text) || strings.Contains(err.Error(), "secret") || server.starts.Load() != c.calls {
				t.Fatalf("%v after %d requests", err, server.starts.Load())
			}
			if got := f.Report().Accounts[0].Start; !got.CanStart || got.Last.OK || got.Last.Message != err.Error() {
				t.Fatalf("%+v", got)
			}
		})
	}
}

func TestAutomaticStart(t *testing.T) {
	dir := t.TempDir()
	resets := testNow.Add(time.Hour)
	server := newCodexServer(codexLimits(40, 10, resets))
	on := true
	open := func() *fixture {
		f := newFixture(t, dir, server.ServeHTTP, account("codex"))
		f.opt.Background = true
		f.opt.AutoStart = func(provider string) (bool, time.Duration) { return on && provider == "codex", 3 * time.Minute }
		return f
	}
	f := open()
	tick := func(want int32, why string) {
		t.Helper()
		f.check(false)
		f.startDue()
		f.checks.Wait()
		if got := server.starts.Load(); got != want {
			t.Fatalf("%d requests, want %d: %s", got, want, why)
		}
	}
	tick(0, "the limit is counting")
	if got := f.Report().Accounts[0].Start; got.AutoAt == nil || !got.AutoAt.Equal(resets.Add(3*time.Minute)) {
		t.Fatalf("%+v", got)
	}
	f.pass(62 * time.Minute)
	server.usage.Store(codexLimits(0, 10, f.at().Add(5*time.Hour)))
	// Without a new check, the reset is one minute too fresh.
	f.startDue()
	f.checks.Wait()
	if server.starts.Load() != 0 {
		t.Fatal("it did not wait after the reset")
	}
	f.pass(time.Minute)
	tick(1, "the limit has reset")
	server.usage.Store(codexLimits(0, 10, f.at().Add(5*time.Hour)))
	for range 4 {
		f.pass(time.Hour)
		tick(1, "it counts, although the provider still says 0%")
	}
	f.Close()
	now := f.at()
	f = open()
	f.pass(now.Sub(testNow))
	tick(1, "a restart must not start it again")
	f.pass(65 * time.Minute)
	server.usage.Store(codexLimits(0, 100, f.at().Add(5*time.Hour)))
	tick(1, "the weekly limit is used up")
	later := func(d time.Duration) {
		f.pass(d)
		server.usage.Store(codexLimits(0, 10, f.at().Add(5*time.Hour)))
	}
	server.answer.Store(func(w http.ResponseWriter) { w.WriteHeader(500) })
	later(10 * time.Minute)
	tick(2, "it is due")
	later(20 * time.Minute)
	tick(2, "a refused start waits an hour")
	server.answer.Store(func(w http.ResponseWriter) {})
	later(41 * time.Minute)
	tick(3, "it is tried again")
	on = false
	later(24 * time.Hour)
	tick(3, "it was turned off")
}

func TestStartWindow(t *testing.T) {
	monthly := Snapshot{Windows: []Window{{Label: "Monthly", Minutes: oneMonth}, {Label: "Spark · Session (5h)", Minutes: fiveHours}}}
	if _, _, ok := startWindow(account("codex"), monthly, testNow); ok {
		t.Fatal("ChatGPT Go has no 5-hour limit of its own")
	}
}

// resetServer lists one usable reset of every provider and answers its use with result.
type resetServer struct {
	list, result, path string
	status             int
	used               []string
}

func (s *resetServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.URL.Path == s.path:
		body, _ := io.ReadAll(r.Body)
		s.used = append(s.used, string(body))
		if s.status != 0 {
			w.WriteHeader(s.status)
		}
		fmt.Fprint(w, s.result)
	case strings.HasSuffix(r.URL.Path, "/rate-limit-reset-credits"), strings.HasSuffix(r.URL.Path, "/GetRemainingResets"), r.URL.Query().Has("at_wall"):
		fmt.Fprint(w, s.list)
	case r.URL.Path == "/api/oauth/profile":
		fmt.Fprint(w, `{"organization":{"uuid":"org-1"}}`)
	default:
		w.WriteHeader(404)
	}
}

func TestUsingASavedReset(t *testing.T) {
	const consume, claudeUse = "/backend-api/wham/rate-limit-reset-credits/consume", "/api/organizations/org-1/reset_rate_limits"
	credits := `{"credits":[{"id":"late","status":"available","expires_at":"2099-02-01T00:00:00Z"},{"id":"soon","status":"available","expires_at":"2099-01-01T00:00:00Z"},{"id":"spent","status":"redeemed"}]}`
	grant := `{"five_hour":{},"cedar_ember":{"eligible":true,"next_grant_id":"g_1","grants":[{"id":"g_1","resets_left":1,"usable_now":%v}]},"juniper_tide":null}`
	session := `{"five_hour":{},"cedar_ember":null,"juniper_tide":{"eligible":true,"arm":"reset","available":true}}`
	grok := string(append([]byte{0, 0, 0, 0, 8}, protoText(10, protoText(10, []byte("grok")))...))
	for name, c := range map[string]struct {
		provider string
		server   resetServer
		sent     string // in the request that uses it; empty when none may be sent
		says     string
		fails    bool
	}{
		"codex uses the one that expires first": {"codex", resetServer{path: consume, list: credits, result: `{"code":"reset","windows_reset":2}`}, `"credit_id":"soon"`, "2 limits are empty", false},
		"codex refuses":                         {"codex", resetServer{path: consume, list: credits, result: `{"code":"nothing_to_reset"}`}, "soon", "did not use the reset", true},
		"codex breaks off":                      {"codex", resetServer{path: consume, list: credits, status: 502}, "soon", "may have been used", true},
		"codex has none":                        {"codex", resetServer{path: consume, list: `{"credits":[]}`}, "", "no saved reset", true},
		"codex does not answer":                 {"codex", resetServer{path: consume, list: `oops`}, "", "nothing was used", true},
		"claude":                                {"claude", resetServer{path: claudeUse, list: fmt.Sprintf(grant, true), result: `{"result":"reset"}`}, `"grant_id":"g_1"`, "empty again", false},
		"claude keeps it for a limit":           {"claude", resetServer{path: claudeUse, list: fmt.Sprintf(grant, false)}, "", "once you reach a limit", true},
		"claude is not at a limit":              {"claude", resetServer{path: claudeUse, list: fmt.Sprintf(grant, true), result: `{"result":"not_limited"}`}, "g_1", "not at a limit", true},
		"claude's 5-hour reset":                 {"claude", resetServer{path: claudeUse, list: session, result: `{"result":"reset"}`}, `{"program":"juniper_tide"}`, "weekly limit still applies", false},
		"grok":                                  {"xai", resetServer{path: "/prod_mc_billing.ConsumerUiSvc/RedeemReset", list: grok}, "\x00\x00\x00\x00\x06\x52\x04grok", "weekly limit is empty", false},
	} {
		t.Run(name, func(t *testing.T) {
			server := c.server
			f := newFixture(t, "", server.ServeHTTP, account(c.provider))
			message, err := f.UseReset(c.provider + "-index")
			f.checks.Wait()
			if err != nil {
				message = err.Error()
			}
			if (err != nil) != c.fails || !strings.Contains(message, c.says) {
				t.Fatalf("%q, %v", message, err)
			}
			if (c.sent == "") != (len(server.used) == 0) || len(server.used) > 1 || (c.sent != "" && !strings.Contains(server.used[0], c.sent)) {
				t.Fatalf("sent %q", server.used)
			}
		})
	}
	f := newFixture(t, "", func(http.ResponseWriter, *http.Request) { t.Error("nothing should be asked") }, account("kiro"))
	if _, err := f.UseReset("kiro-index"); err == nil {
		t.Fatal("Kiro has no resets")
	}
}
