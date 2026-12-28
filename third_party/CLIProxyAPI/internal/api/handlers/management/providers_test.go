package management

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	sdkAuth "github.com/router-for-me/CLIProxyAPI/v7/sdk/auth"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	cliproxyexecutor "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/executor"
)

const syntheticSecret = "synthetic-secret-0123456789abcdefghij"

// renewer is an executor that can only renew sign-ins.
type renewer struct {
	provider string
	err      error
}

func (r renewer) Identifier() string { return r.provider }
func (r renewer) Refresh(_ context.Context, auth *coreauth.Auth) (*coreauth.Auth, error) {
	if r.err != nil {
		return nil, r.err
	}
	auth.Metadata["access_token"] = "renewed-" + syntheticSecret
	return auth, nil
}
func (r renewer) Execute(context.Context, *coreauth.Auth, cliproxyexecutor.Request, cliproxyexecutor.Options) (cliproxyexecutor.Response, error) {
	return cliproxyexecutor.Response{}, errors.New("not used")
}
func (r renewer) ExecuteStream(context.Context, *coreauth.Auth, cliproxyexecutor.Request, cliproxyexecutor.Options) (*cliproxyexecutor.StreamResult, error) {
	return nil, errors.New("not used")
}
func (r renewer) CountTokens(context.Context, *coreauth.Auth, cliproxyexecutor.Request, cliproxyexecutor.Options) (cliproxyexecutor.Response, error) {
	return cliproxyexecutor.Response{}, errors.New("not used")
}
func (r renewer) HttpRequest(context.Context, *coreauth.Auth, *http.Request) (*http.Response, error) {
	return nil, errors.New("not used")
}

// consoleHandler has a config file and account files of its own, and no way to the internet.
func consoleHandler(t *testing.T, provider fakeProvider, files map[string]map[string]any) *Handler {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("WRITABLE_PATH", dir)
	t.Setenv("MANAGEMENT_PASSWORD", "")
	cfg := &config.Config{AuthDir: filepath.Join(dir, "accounts")}
	configPath := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(configPath, []byte("port: 8317\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	store := sdkAuth.NewFileTokenStore()
	store.SetBaseDir(cfg.AuthDir)
	manager := coreauth.NewManager(store, nil, nil)
	for name, metadata := range files {
		id := name
		auth := &coreauth.Auth{ID: id, FileName: name, Provider: metadata["type"].(string), Status: coreauth.StatusActive,
			Metadata: metadata, Attributes: map[string]string{"path": filepath.Join(cfg.AuthDir, name)}}
		if err := os.MkdirAll(cfg.AuthDir, 0o700); err != nil {
			t.Fatal(err)
		}
		data, _ := json.Marshal(metadata)
		if err := os.WriteFile(auth.Attributes["path"], data, 0o600); err != nil {
			t.Fatal(err)
		}
		store.Loaded(auth)
		if _, err := manager.Register(t.Context(), auth); err != nil {
			t.Fatal(err)
		}
	}
	h := NewHandler(cfg, configPath, manager)
	h.tokenStore = store
	h.accounts.transport = func(*coreauth.Auth) http.RoundTripper { return provider }
	t.Cleanup(func() {
		if service := h.accounts.limits.Load(); service != nil {
			service.Close()
		}
	})
	return h
}

func claudeFile() map[string]any {
	return map[string]any{"type": "claude", "email": "one@example.com", "access_token": syntheticSecret, "refresh_token": "r-" + syntheticSecret}
}

func offline(*http.Request, string) (int, string) { return 0, "" }

func TestSwitchingAProviderLeavesItsOtherExclusions(t *testing.T) {
	h := consoleHandler(t, offline, map[string]map[string]any{"claude-one.json": claudeFile()})
	h.cfg.OAuthExcludedModels = map[string][]string{"claude": {"claude-old"}, "codex": {"gpt-old"}}
	h.cfg.OpenAICompatibility = []config.OpenAICompatibility{{Name: "OpenRouter", BaseURL: "https://openrouter.ai/api/v1", APIKeyEntries: []config.OpenAICompatibilityAPIKey{{APIKey: syntheticSecret}}}}

	for range 2 { // switching off twice adds one "*"
		if rec := call(t, h.PatchProviderStatus, http.MethodPatch, "", `{"provider":"claude","disabled":true}`); rec.Code != 200 {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
	}
	if got := h.cfg.OAuthExcludedModels; !slices.Equal(got["claude"], []string{"claude-old", "*"}) || !slices.Equal(got["codex"], []string{"gpt-old"}) {
		t.Fatalf("%v", got)
	}
	saved, err := os.ReadFile(h.configFilePath)
	if err != nil || !strings.Contains(string(saved), "claude-old") {
		t.Fatalf("not saved: %s %v", saved, err)
	}
	var list struct{ Providers []providerEntry }
	_ = json.Unmarshal(call(t, h.GetProviders, http.MethodGet, "", "").Body.Bytes(), &list)
	if len(list.Providers) != 2 || list.Providers[0] != (providerEntry{"claude", "Claude", "account", 1, 0, true}) || list.Providers[1].Kind != "compatible" || list.Providers[1].Accounts != 1 {
		t.Fatalf("%+v", list)
	}
	if got := h.limits().Report().Accounts[0].State; got != "off" {
		t.Fatalf("the limits of a provider that is off: %s", got)
	}
	if rec := call(t, h.PatchProviderStatus, http.MethodPatch, "", `{"provider":"claude","disabled":false}`); rec.Code != 200 || !slices.Equal(h.cfg.OAuthExcludedModels["claude"], []string{"claude-old"}) {
		t.Fatalf("%d %v", rec.Code, h.cfg.OAuthExcludedModels)
	}
	if rec := call(t, h.PatchProviderStatus, http.MethodPatch, "", `{"provider":"openrouter","disabled":true}`); rec.Code != 200 || !h.cfg.OpenAICompatibility[0].Disabled || h.cfg.OpenAICompatibility[0].APIKeyEntries[0].APIKey != syntheticSecret {
		t.Fatalf("%d %+v", rec.Code, h.cfg.OpenAICompatibility)
	}
	if rec := call(t, h.PatchProviderStatus, http.MethodPatch, "", `{"provider":"nobody","disabled":true}`); rec.Code != 404 {
		t.Fatalf("%d", rec.Code)
	}
}

func TestQuotaAnswersAndHoldsNoCredentials(t *testing.T) {
	usage := func(r *http.Request, _ string) (int, string) {
		switch {
		case r.URL.Host != "api.anthropic.com" && r.URL.Host != "status.anthropic.com":
			t.Errorf("asked %s", r.URL.Host)
		case r.URL.Host == "status.anthropic.com":
			if r.Header.Get("Authorization") != "" {
				t.Error("the status page got a token")
			}
			return 200, `{"status":{"indicator":"none","description":"All Systems Operational"}}`
		case r.Header.Get("Authorization") != "Bearer "+syntheticSecret:
			t.Error("wrong token")
		case r.URL.Path == "/api/oauth/profile":
			return 200, `{"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_20x"}}`
		case r.URL.RawQuery == "":
			return 200, `{"five_hour":{"utilization":91.2,"resets_at":"2099-01-01T00:00:00Z"}}`
		}
		return 500, "body-" + syntheticSecret
	}
	h := consoleHandler(t, usage, map[string]map[string]any{"claude-one.json": claudeFile(), "kimi-1.json": {"type": "kimi", "access_token": "k-" + syntheticSecret}})
	h.authManager.RegisterExecutor(renewer{provider: "claude"})

	first := call(t, h.GetQuota, http.MethodGet, "", "").Body.String()
	if rec := call(t, h.PostQuotaRefresh, http.MethodPost, "", `{}`); rec.Code != http.StatusAccepted {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
	var report struct {
		Checking bool
		Accounts []struct {
			AuthIndex string `json:"auth_index"`
			Name      string
			State     string
			Headline  *struct {
				WindowID string `json:"window_id"`
			}
		}
	}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		_ = json.Unmarshal(call(t, h.GetQuota, http.MethodGet, "", "").Body.Bytes(), &report)
		if (!report.Checking && report.Accounts[0].State != "checking") || time.Now().After(deadline) {
			break
		}
	}
	if len(report.Accounts) != 2 || report.Accounts[0].State != "ok" || report.Accounts[0].Headline.WindowID != "five_hour" || report.Accounts[1].State != "unsupported" {
		t.Fatalf("%+v", report)
	}
	if rec := call(t, h.PostQuotaRefresh, http.MethodPost, "", `{"auth_index":"nobody"}`); rec.Code != 404 {
		t.Fatalf("%d", rec.Code)
	}

	files := decode(t, call(t, h.ListAuthFiles, http.MethodGet, "", "").Body.Bytes())["files"].([]any)
	claude, kimi := files[0].(map[string]any), files[1].(map[string]any)
	if plan, _ := claude["plan"].(map[string]any); plan["type"] != "max" || plan["label"] != "Max 20x" || claude["can_refresh"] != true || kimi["can_refresh"] != false {
		t.Fatalf("%v %v", claude, kimi)
	}
	if claude["auth_index"] != report.Accounts[0].AuthIndex {
		t.Fatal("/quota and /auth-files name the account differently")
	}

	answers := map[string]string{"first quota": first}
	for name, get := range map[string]func() *httptest.ResponseRecorder{
		"quota":           func() *httptest.ResponseRecorder { return call(t, h.GetQuota, http.MethodGet, "", "") },
		"forecast":        func() *httptest.ResponseRecorder { return call(t, h.GetQuotaForecast, http.MethodGet, "", "") },
		"providers":       func() *httptest.ResponseRecorder { return call(t, h.GetProviders, http.MethodGet, "", "") },
		"provider status": func() *httptest.ResponseRecorder { return call(t, h.GetProviderStatus, http.MethodGet, "", "") },
		"auth files":      func() *httptest.ResponseRecorder { return call(t, h.ListAuthFiles, http.MethodGet, "", "") },
		"client info":     func() *httptest.ResponseRecorder { return call(t, h.GetClientInfo, http.MethodGet, "", "") },
		"renew": func() *httptest.ResponseRecorder {
			return call(t, h.PostAuthFileRefresh, http.MethodPost, "", `{"name":"claude-one.json"}`)
		},
	} {
		answers[name] = get().Body.String()
	}
	tokenLike := regexp.MustCompile(`synthetic-secret|Bearer |sk-|eyJ|(?i)"[^"]*(access_token|refresh_token|api_key|client_secret|device_code)[^"]*":`)
	for name, body := range answers {
		if found := tokenLike.FindString(body); found != "" || strings.Contains(body, "null,null") {
			t.Errorf("%s holds %q", name, found)
		}
	}
}

func TestRenewingAnAccount(t *testing.T) {
	h := consoleHandler(t, offline, map[string]map[string]any{"claude-one.json": claudeFile(), "gemini.json": {"type": "gemini-cli", "access_token": "x"}})
	h.authManager.RegisterExecutor(renewer{provider: "claude"})
	renew := func(name string) *httptest.ResponseRecorder {
		return call(t, h.PostAuthFileRefresh, http.MethodPost, "", `{"name":"`+name+`"}`)
	}
	rec := renew("claude-one.json")
	at, err := time.Parse(time.RFC3339, decode(t, rec.Body.Bytes())["renewed_at"].(string))
	if rec.Code != 200 || err != nil || time.Since(at) > time.Minute {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
	if data, _ := os.ReadFile(filepath.Join(h.cfg.AuthDir, "claude-one.json")); !strings.Contains(string(data), "renewed-"+syntheticSecret) {
		t.Fatal("the renewed sign-in was not saved")
	}
	for name, want := range map[string]int{"gemini.json": 409, "gone.json": 404, "": 400} {
		if rec = renew(name); rec.Code != want {
			t.Errorf("%q: %d %s", name, rec.Code, rec.Body)
		}
	}
	h.authManager.RegisterExecutor(renewer{"claude", errors.New(`token refresh failed with status 400: {"error":"invalid_grant"}`)})
	if rec = renew("claude-one.json"); rec.Code != 409 || !strings.Contains(rec.Body.String(), cannotRenewMessage) {
		t.Errorf("a refused renewal: %d %s", rec.Code, rec.Body)
	}
	h.authManager.RegisterExecutor(renewer{"claude", errors.New("dial tcp: no route to host")})
	if rec = renew("claude-one.json"); rec.Code != 502 || strings.Contains(rec.Body.String(), "dial") {
		t.Errorf("no connection: %d %s", rec.Code, rec.Body)
	}
	// On a Mac the app renews the sign-ins.
	h.authManager.SetConfig(&config.Config{DisableAuthRefresh: true})
	h.authManager.RegisterExecutor(renewer{provider: "claude"})
	if rec = renew("claude-one.json"); rec.Code != 409 {
		t.Errorf("a sign-in of another program: %d %s", rec.Code, rec.Body)
	}
}

func TestNicknames(t *testing.T) {
	h := consoleHandler(t, offline, map[string]map[string]any{"claude-one.json": claudeFile()})
	rename := func(value string) (int, any) {
		body, _ := json.Marshal(map[string]string{"name": "claude-one.json", "nickname": value})
		code := call(t, h.PatchAuthFileFields, http.MethodPatch, "", string(body)).Code
		files := decode(t, call(t, h.ListAuthFiles, http.MethodGet, "", "").Body.Bytes())["files"].([]any)
		return code, files[0].(map[string]any)["nickname"]
	}
	if code, got := rename("  Billing "); code != 200 || got != "Billing" {
		t.Fatalf("%d %v", code, got)
	}
	if code, got := rename("two\nlines"); code != 400 || got != "Billing" {
		t.Fatalf("%d %v", code, got)
	}
	if code, got := rename(strings.Repeat("ä", 70)); code != 200 || got != strings.Repeat("ä", 60) {
		t.Fatalf("%d %v", code, got)
	}
	if code, got := rename(""); code != 200 || got != nil {
		t.Fatalf("%d %v", code, got)
	}
	if data, _ := os.ReadFile(filepath.Join(h.cfg.AuthDir, "claude-one.json")); strings.Contains(string(data), "nickname") || !strings.Contains(string(data), syntheticSecret) {
		t.Fatalf("the file kept the name or lost the sign-in")
	}
	if rec := call(t, h.PatchAuthFileFields, http.MethodPatch, "", `{"name":"claude-one.json","nickname":7}`); rec.Code != 400 {
		t.Fatalf("%d", rec.Code)
	}
}

func TestAddingAProviderByAddress(t *testing.T) {
	h := consoleHandler(t, offline, nil)
	add := func(body string) (int, string) {
		rec := call(t, h.PostOpenAICompat, http.MethodPost, "", body)
		return rec.Code, rec.Body.String()
	}
	good := `{"name":"openrouter","base-url":"https://openrouter.ai/api/v1/","api-key":"` + syntheticSecret + `","headers":{"X-Title":"a"},"models":[{"name":"x/y"},{"name":" "}]}`
	if code, body := add(good); code != 200 || strings.Contains(body, syntheticSecret) {
		t.Fatalf("%d %s", code, body)
	}
	got := h.cfg.OpenAICompatibility[0]
	if got.BaseURL != "https://openrouter.ai/api/v1" || got.APIKeyEntries[0].APIKey != syntheticSecret || len(got.Models) != 1 || got.Models[0].Alias != "x/y" {
		t.Fatalf("%+v", got)
	}
	for body, want := range map[string]int{
		good: 409, strings.Replace(good, "openrouter", "OpenRouter", 1): 409, `{"name":"claude","base-url":"https://a.example"}`: 409,
		`{"name":"","base-url":"https://a.example"}`: 400, `{"name":"a","base-url":"ftp://a.example"}`: 400,
		`{"name":"a","base-url":"https://user:pw@a.example"}`: 400, `{"name":"a"}`: 400, `{"name":"local","base-url":"http://127.0.0.1:11434/v1"}`: 200,
	} {
		if code, answer := add(body); code != want {
			t.Errorf("%s: %d %s", body, code, answer)
		}
	}
	if len(h.cfg.OpenAICompatibility) != 2 {
		t.Fatalf("%+v", h.cfg.OpenAICompatibility)
	}
}

func TestAskingAProviderForItsModels(t *testing.T) {
	stolen := false
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { stolen = true; _, _ = w.Write([]byte(`{"data":[]}`)) }))
	defer other.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+syntheticSecret || r.Header.Get("X-Title") != "a" {
			w.WriteHeader(401)
			return
		}
		switch r.URL.Path {
		case "/v1/models":
			_, _ = w.Write([]byte(`{"object":"list","data":[{"id":"x/y","object":"model"},{"id":"x/z"},{"id":"x/y"}]}`))
		case "/away/models":
			http.Redirect(w, r, other.URL+"/models", http.StatusFound)
		case "/big/models":
			_, _ = w.Write([]byte(`{"data":[{"id":"` + strings.Repeat("a", maxModelList) + `"}]}`))
		case "/list/models":
			_, _ = w.Write([]byte(`[{"id":"plain"}]`))
		default:
			_, _ = w.Write([]byte(`<html>hello</html>`))
		}
	}))
	defer server.Close()
	h := consoleHandler(t, nil, nil)
	h.accounts.transport = nil // the real one, to the local server
	h.cfg.OpenAICompatibility = []config.OpenAICompatibility{{Name: "saved", BaseURL: server.URL + "/v1", Headers: map[string]string{"X-Title": "a"},
		APIKeyEntries: []config.OpenAICompatibilityAPIKey{{APIKey: syntheticSecret}}}}
	at := func(path string) string {
		body, _ := json.Marshal(map[string]any{"base-url": server.URL + path, "api-key": syntheticSecret, "headers": map[string]string{"X-Title": "a"}})
		return string(body)
	}
	for body, want := range map[string]struct {
		status int
		answer string
	}{
		at("/v1"): {200, `{"models":["x/y","x/z"]}`}, at("/list"): {200, `{"models":["plain"]}`}, `{"name":"saved"}`: {200, `{"models":["x/y","x/z"]}`},
		at("/away"): {502, noModelListMessage}, at("/big"): {502, noModelListMessage}, at("/page"): {502, noModelListMessage},
		`{"base-url":"` + server.URL + `/v1","api-key":"wrong"}`: {502, noModelListMessage},
		`{"base-url":"file:///etc/passwd"}`:                      {400, "https://"}, `{"name":"nobody"}`: {404, providerNotFoundMessage},
	} {
		rec := call(t, h.PostOpenAICompatModels, http.MethodPost, "", body)
		if rec.Code != want.status || !strings.Contains(rec.Body.String(), want.answer) {
			t.Errorf("%.120s: %d %.200s", body, rec.Code, rec.Body)
		}
	}
	if stolen {
		t.Fatal("the request followed a redirect to another host")
	}
}

func TestClientInfoGivesThePublicAddress(t *testing.T) {
	t.Setenv(clientPortEnv, "")
	h := &Handler{cfg: &config.Config{Port: 8317, PublicHost: "pi.example.ts.net"}}
	info := func() map[string]any { return decode(t, call(t, h.GetClientInfo, http.MethodGet, "", "").Body.Bytes()) }
	got := info()
	if got["public_base_url"] != "https://pi.example.ts.net" || got["client_base_url"] != "http://localhost:8317" || got["hostname"] == nil || got["app"] != desktopApp(runtime.GOOS, 8317) {
		t.Fatalf("%v", got)
	}
	if _, err := time.Parse(time.RFC3339, got["started_at"].(string)); err != nil {
		t.Fatal(err)
	}
	h.cfg.PublicHost = ""
	if got = info(); got["public_base_url"] != "" {
		t.Fatalf("%v", got)
	}
	for _, c := range []struct {
		goos, env string
		port      int
		want      string
	}{{"linux", "", 8318, "none"}, {"windows", "", 8317, "windows"}, {"darwin", "", 8318, "mac"}, {"darwin", "", 8317, "none"}, {"darwin", "9000", 9001, "mac"}, {"linux", "9000", 9001, "none"}} {
		t.Setenv(clientPortEnv, c.env)
		if got := desktopApp(c.goos, c.port); got != c.want {
			t.Errorf("%+v = %s", c, got)
		}
	}
}

func TestKeyFilesAreNotAProvider(t *testing.T) {
	h := consoleHandler(t, nil, map[string]map[string]any{
		"claude-one.json": {"type": "claude", "email": "one@example.com"},
		"keys-one.json":   {"type": "openai-compat", "api_key": syntheticSecret},
	})
	h.cfg.OpenAICompatibility = []config.OpenAICompatibility{{Name: "opencode-go", BaseURL: "https://opencode.ai/zen/go/v1",
		APIKeyEntries: []config.OpenAICompatibilityAPIKey{{APIKey: syntheticSecret + "1"}, {APIKey: syntheticSecret + "2"}}}}
	recorder := httptest.NewRecorder()
	c, _ := gin.CreateTestContext(recorder)
	h.GetProviders(c)
	var got struct{ Providers []providerEntry }
	if err := json.Unmarshal(recorder.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if len(got.Providers) != 2 || got.Providers[0].ID != "claude" || got.Providers[1].ID != "opencode-go" || got.Providers[1].Accounts != 2 {
		t.Errorf("providers = %+v", got.Providers)
	}
}

func TestLastFailure(t *testing.T) {
	start := time.Date(2026, 12, 28, 7, 0, 0, 0, time.UTC)
	refused := func(at time.Time) *coreauth.ModelState {
		return &coreauth.ModelState{Status: coreauth.StatusError, Unavailable: true, UpdatedAt: at, NextRetryAfter: at.Add(time.Minute),
			LastError: &coreauth.Error{HTTPStatus: 429, Message: "rate_limit_error"}}
	}
	answered := func(at time.Time) *coreauth.ModelState {
		return &coreauth.ModelState{Status: coreauth.StatusActive, UpdatedAt: at}
	}
	broken := func(states map[string]*coreauth.ModelState) *coreauth.Auth {
		return &coreauth.Auth{Status: coreauth.StatusError, ModelStates: states}
	}
	if got := lastFailureOf(&coreauth.Auth{Status: coreauth.StatusActive}); got != nil {
		t.Errorf("a working account has the failure %+v", got)
	}
	got := lastFailureOf(broken(map[string]*coreauth.ModelState{"a": refused(start), "b": refused(start.Add(time.Hour)), "c": answered(start.Add(time.Minute))}))
	if got.Status != 429 || !got.At.Equal(start.Add(time.Hour)) || got.RetryAt == nil || !got.RetryAt.Equal(start.Add(time.Hour+time.Minute)) || got.AnsweredSince {
		t.Errorf("failure = %+v", got)
	}
	if got = lastFailureOf(broken(map[string]*coreauth.ModelState{"a": refused(start), "c": answered(start.Add(time.Second))})); !got.AnsweredSince {
		t.Error("an answer to another model does not count")
	}
	whole := &coreauth.Auth{Status: coreauth.StatusError, UpdatedAt: start, LastError: &coreauth.Error{HTTPStatus: 401}}
	if got = lastFailureOf(whole); got.Status != 401 || got.RetryAt != nil || got.AnsweredSince {
		t.Errorf("failure of the whole account = %+v", got)
	}
}
