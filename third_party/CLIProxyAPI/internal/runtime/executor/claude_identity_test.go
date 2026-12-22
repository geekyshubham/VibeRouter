package executor

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/runtime/executor/helps"
	cliproxyauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	cliproxyexecutor "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/executor"
	sdktranslator "github.com/router-for-me/CLIProxyAPI/v7/sdk/translator"
	"github.com/tidwall/gjson"
)

// sentByClaudeExecutor returns the request that reaches the provider.
func sentByClaudeExecutor(t *testing.T, call, format, token string, cloak *config.CloakConfig, incoming http.Header, payload string) (http.Header, []byte) {
	t.Helper()
	var headers http.Header
	var body []byte
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		headers = r.Header.Clone()
		body, _ = io.ReadAll(r.Body)
		if call == "count" {
			_, _ = w.Write([]byte(`{"input_tokens":1}`))
			return
		}
		_, _ = w.Write([]byte("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"m\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n"))
	}))
	defer server.Close()

	gin.SetMode(gin.TestMode)
	gc, _ := gin.CreateTestContext(httptest.NewRecorder())
	gc.Request = httptest.NewRequest(http.MethodPost, "/v1/messages", bytes.NewReader([]byte(payload)))
	gc.Request.Header = incoming
	ctx := context.WithValue(t.Context(), "gin", gc)

	exec := NewClaudeExecutor(&config.Config{ClaudeKey: []config.ClaudeKey{{APIKey: token, BaseURL: server.URL, Cloak: cloak}}})
	auth := &cliproxyauth.Auth{Attributes: map[string]string{"api_key": token, "base_url": server.URL}}
	req := cliproxyexecutor.Request{Model: "claude-sonnet-4-6", Payload: []byte(payload)}
	opts := cliproxyexecutor.Options{SourceFormat: sdktranslator.FromString(format)}
	var err error
	switch call {
	case "count":
		_, err = exec.CountTokens(ctx, auth, req, opts)
	case "stream":
		var result *cliproxyexecutor.StreamResult
		if result, err = exec.ExecuteStream(ctx, auth, req, opts); err == nil {
			for range result.Chunks {
			}
		}
	default:
		_, err = exec.Execute(ctx, auth, req, opts)
	}
	if err != nil {
		t.Fatalf("%s: %v", call, err)
	}
	return headers, body
}

func TestOtherToolsAreNotPresentedAsClaudeCode(t *testing.T) {
	const payload = `{"max_tokens":10,"system":"You are OtherTool.","tools":[{"name":"bash","input_schema":{"type":"object"}}],"messages":[{"role":"user","content":"hi"}]}`
	for _, call := range []string{"execute", "stream", "count"} {
		for name, cloak := range map[string]*config.CloakConfig{"no settings": nil, "no mode": {}, "never": {Mode: "never"}} {
			t.Run(call+", "+name, func(t *testing.T) {
				headers, body := sentByClaudeExecutor(t, call, "claude", "sk-ant-oat-fixture", cloak, http.Header{"User-Agent": {"OtherTool/1.0"}}, payload)
				if got := headers.Get("User-Agent"); got != "OtherTool/1.0" {
					t.Errorf("User-Agent = %q", got)
				}
				for header := range headers {
					if header == "X-App" || strings.HasPrefix(header, "X-Stainless-") || strings.HasPrefix(header, "X-Claude-Code-") {
						t.Errorf("%s was made up", header)
					}
				}
				if got := headers.Get("Anthropic-Beta"); got != "interleaved-thinking-2025-05-14,oauth-2025-04-20" {
					t.Errorf("Anthropic-Beta = %q", got)
				}
				system := gjson.GetBytes(body, "system")
				if text := system.String(); system.IsArray() {
					if text = system.Get("0.text").String(); text != "You are OtherTool." || system.Get("#").Int() != 1 {
						t.Errorf("system = %s", system.Raw)
					}
				} else if text != "You are OtherTool." {
					t.Errorf("system = %s", system.Raw)
				}
				if got := gjson.GetBytes(body, "tools.0.name").String(); got != "bash" {
					t.Errorf("tool name = %q", got)
				}
				if gjson.GetBytes(body, "metadata").Exists() || bytes.Contains(body, []byte("Claude Code")) || bytes.Contains(body, []byte("billing-header")) {
					t.Errorf("body = %s", body)
				}
			})
		}
	}
}

func TestTranslatedRequestsHaveNoClaudeCodeUserID(t *testing.T) {
	for format, payload := range map[string]string{
		"openai":          `{"messages":[{"role":"user","content":"hi"}]}`,
		"openai-response": `{"input":"hi"}`,
		"gemini":          `{"contents":[{"role":"user","parts":[{"text":"hi"}]}]}`,
	} {
		headers, body := sentByClaudeExecutor(t, "execute", format, "key-123", nil, http.Header{}, payload)
		if gjson.GetBytes(body, "metadata").Exists() {
			t.Errorf("%s: metadata = %s", format, gjson.GetBytes(body, "metadata").Raw)
		}
		if got := headers.Get("User-Agent"); !strings.HasPrefix(got, "VibeRouter/") {
			t.Errorf("%s: User-Agent = %q", format, got)
		}
	}
}

func TestBetasOfTheClientAndTheBodyAreBothKept(t *testing.T) {
	incoming := http.Header{"User-Agent": {"OtherTool/1.0"}, "Anthropic-Beta": {"feature-a"}}
	headers, body := sentByClaudeExecutor(t, "execute", "claude", "key-123", nil, incoming, `{"max_tokens":10,"betas":["feature-b","feature-a"],"messages":[{"role":"user","content":"hi"}]}`)
	if got := headers.Get("Anthropic-Beta"); got != "feature-a,feature-b" {
		t.Errorf("Anthropic-Beta = %q", got)
	}
	if gjson.GetBytes(body, "betas").Exists() {
		t.Error("betas stayed in the body")
	}
}

func TestCloakingNeedsAnExplicitMode(t *testing.T) {
	for _, test := range []struct {
		mode, client string
		want         bool
	}{
		{"", "curl/8", false}, {"never", "curl/8", false}, {"typo", "curl/8", false},
		{"auto", "curl/8", true}, {" Always ", "curl/8", true},
		{"auto", "claude-cli/2.1.295", false}, {"always", "claude-cli/2.1.295", true},
	} {
		if got := helps.ShouldCloak(test.mode, test.client); got != test.want {
			t.Errorf("ShouldCloak(%q, %q) = %v", test.mode, test.client, got)
		}
	}
}
