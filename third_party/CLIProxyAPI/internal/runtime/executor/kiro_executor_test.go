package executor

import (
	"context"
	"encoding/binary"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	kiroauth "github.com/router-for-me/CLIProxyAPI/v7/internal/auth/kiro"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/registry"
	_ "github.com/router-for-me/CLIProxyAPI/v7/internal/translator"
	cliproxyauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	cliproxyexecutor "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/executor"
	sdktranslator "github.com/router-for-me/CLIProxyAPI/v7/sdk/translator"
	"github.com/tidwall/gjson"
)

func kiroFrame(event, payload string) string {
	header := "\x0b:event-type\x07\x00" + string(rune(len(event))) + event
	out := binary.BigEndian.AppendUint32(nil, uint32(16+len(header)+len(payload)))
	out = binary.BigEndian.AppendUint32(out, uint32(len(header)))
	return string(out) + "\x00\x00\x00\x00" + header + payload + "\x00\x00\x00\x00"
}

func kiroTestExecutor(t *testing.T, handler http.HandlerFunc) *KiroExecutor {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	executor := NewKiroExecutor(&config.Config{})
	base := func(string) string { return server.URL }
	executor.endpoint = base
	executor.client = func(string) *kiroauth.Client {
		client := kiroauth.NewClient(nil, "")
		client.OIDCBase, client.APIBase, client.SocialBase = base, base, base
		return client
	}
	return executor
}

func kiroTestAuth(id string) *cliproxyauth.Auth {
	return &cliproxyauth.Auth{ID: id, Provider: "kiro", Status: cliproxyauth.StatusActive, Attributes: map[string]string{}, Metadata: map[string]any{
		"type": "kiro", "auth_method": "social", "access_token": "token-" + id, "refresh_token": "refresh-" + id,
		"profile_arn": "arn:test", "expired": time.Now().Add(time.Hour).Format(time.RFC3339),
	}}
}

func kiroRequest(format, body string) (cliproxyexecutor.Request, cliproxyexecutor.Options) {
	return cliproxyexecutor.Request{Model: "kiro/claude-sonnet-5", Payload: []byte(body)},
		cliproxyexecutor.Options{SourceFormat: sdktranslator.FromString(format), OriginalRequest: []byte(body)}
}

const kiroHello = `{"model":"kiro/claude-sonnet-5","max_tokens":100,"messages":[{"role":"user","content":"Hi"}]}`

func kiroDrain(t *testing.T, result *cliproxyexecutor.StreamResult) (string, error) {
	t.Helper()
	var output strings.Builder
	for chunk := range result.Chunks {
		if chunk.Err != nil {
			return output.String(), chunk.Err
		}
		output.Write(chunk.Payload)
	}
	return output.String(), nil
}

func TestKiroAnswersClaudeAndOpenAIClients(t *testing.T) {
	executor := kiroTestExecutor(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if r.Header.Get("Authorization") != "Bearer token-a" || gjson.GetBytes(body, "profileArn").String() != "arn:test" ||
			gjson.GetBytes(body, "conversationState.currentMessage.userInputMessage.modelId").String() != "claude-sonnet-5" {
			t.Errorf("unexpected request: %s", body)
		}
		_, _ = io.WriteString(w, kiroFrame("assistantResponseEvent", `{"content":"Hel"}`)+kiroFrame("assistantResponseEvent", `{"content":"lo"}`)+
			kiroFrame("toolUseEvent", `{"toolUseId":"t1","name":"Bash","input":"{\"command\":"}`)+kiroFrame("toolUseEvent", `{"toolUseId":"t1","input":"\"ls\"}","stop":true}`))
	})
	req, opts := kiroRequest("claude", kiroHello)
	resp, err := executor.Execute(context.Background(), kiroTestAuth("a"), req, opts)
	if err != nil || gjson.GetBytes(resp.Payload, "content.0.text").String() != "Hello" || gjson.GetBytes(resp.Payload, "content.1.input.command").String() != "ls" || gjson.GetBytes(resp.Payload, "stop_reason").String() != "tool_use" {
		t.Fatalf("%v %s", err, resp.Payload)
	}
	req, opts = kiroRequest("openai", kiroHello)
	resp, err = executor.Execute(context.Background(), kiroTestAuth("a"), req, opts)
	if err != nil || gjson.GetBytes(resp.Payload, "choices.0.message.content").String() != "Hello" || gjson.GetBytes(resp.Payload, "choices.0.message.tool_calls.0.function.name").String() != "Bash" {
		t.Fatalf("%v %s", err, resp.Payload)
	}
	for format, wanted := range map[string]string{"claude": "event: message_stop", "openai": `"finish_reason":"tool_calls"`, "openai-response": "response.completed"} {
		req, opts = kiroRequest(format, kiroHello)
		if format == "openai-response" {
			req, opts = kiroRequest(format, `{"model":"kiro/claude-sonnet-5","input":[{"role":"user","content":[{"type":"input_text","text":"Hi"}]}],"reasoning":{"effort":"high"}}`)
		}
		stream, errStream := executor.ExecuteStream(context.Background(), kiroTestAuth("a"), req, opts)
		if errStream != nil {
			t.Fatal(errStream)
		}
		output, errStream := kiroDrain(t, stream)
		if errStream != nil || !strings.Contains(output, wanted) || !strings.Contains(output, "Hel") {
			t.Errorf("%s: %v %s", format, errStream, output)
		}
	}
}

func TestKiroRetriesOnlyBeforeOutput(t *testing.T) {
	calls := 0
	executor := kiroTestExecutor(t, func(w http.ResponseWriter, r *http.Request) {
		calls++
		body, _ := io.ReadAll(r.Body)
		if gjson.GetBytes(body, "additionalModelRequestFields").Exists() {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = io.WriteString(w, `{"message":"additionalModelRequestFields is not allowed"}`)
			return
		}
		_, _ = io.WriteString(w, kiroFrame("assistantResponseEvent", `{"content":"partial"}`)+kiroFrame("throttlingException", `{"message":"slow"}`))
	})
	req, opts := kiroRequest("claude", `{"messages":[{"role":"user","content":"Hi"}],"output_config":{"effort":"high"}}`)
	stream, err := executor.ExecuteStream(context.Background(), kiroTestAuth("a"), req, opts)
	if err != nil {
		t.Fatal(err)
	}
	output, err := kiroDrain(t, stream)
	status, ok := err.(statusErr)
	if !ok || status.code != http.StatusTooManyRequests || !strings.Contains(output, "partial") || calls != 2 {
		t.Fatalf("calls %d, error %v, output %s", calls, err, output)
	}
}

func TestKiroOpensAStreamThatStaysSilent(t *testing.T) {
	previous := kiroHoldLimit
	kiroHoldLimit = 20 * time.Millisecond
	defer func() { kiroHoldLimit = previous }()
	release := make(chan struct{})
	executor := kiroTestExecutor(t, func(w http.ResponseWriter, _ *http.Request) {
		<-release
		_, _ = io.WriteString(w, kiroFrame("assistantResponseEvent", `{"content":"late"}`))
	})
	req, opts := kiroRequest("claude", kiroHello)
	stream, err := executor.ExecuteStream(context.Background(), kiroTestAuth("a"), req, opts)
	if err != nil {
		t.Fatal(err)
	}
	first := <-stream.Chunks
	close(release)
	if !strings.Contains(string(first.Payload), "message_start") {
		t.Fatalf("first chunk %s", first.Payload)
	}
	if output, errDrain := kiroDrain(t, stream); errDrain != nil || strings.Contains(output, "message_start") || !strings.Contains(output, "late") {
		t.Fatalf("%v %s", errDrain, output)
	}
}

func TestKiroMovesToTheNextAccountAndRenewsExpiredSessions(t *testing.T) {
	executor := kiroTestExecutor(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/refreshToken":
			_, _ = io.WriteString(w, `{"accessToken":"renewed","refreshToken":"rotated","expiresIn":3600}`)
		case r.Header.Get("Authorization") == "Bearer renewed":
			_, _ = io.WriteString(w, kiroFrame("assistantResponseEvent", `{"content":"from b"}`))
		default:
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = io.WriteString(w, `{"reason":"MONTHLY_REQUEST_COUNT"}`)
		}
	})
	manager := cliproxyauth.NewManager(nil, nil, nil)
	manager.RegisterExecutor(executor)
	second := kiroTestAuth("b")
	second.Metadata["expired"] = time.Now().Add(-time.Hour).Format(time.RFC3339)
	for _, auth := range []*cliproxyauth.Auth{kiroTestAuth("a"), second} {
		registry.GetGlobalRegistry().RegisterClient(auth.ID, "kiro", registry.GetKiroModels())
		t.Cleanup(func() { registry.GetGlobalRegistry().UnregisterClient(auth.ID) })
		if _, err := manager.Register(context.Background(), auth); err != nil {
			t.Fatal(err)
		}
	}
	for range 2 {
		req, opts := kiroRequest("claude", kiroHello)
		stream, err := manager.ExecuteStream(context.Background(), []string{"kiro"}, req, opts)
		if err != nil {
			t.Fatal(err)
		}
		if output, errDrain := kiroDrain(t, stream); errDrain != nil || !strings.Contains(output, "from b") {
			t.Fatalf("%v %s", errDrain, output)
		}
	}
	if saved, _ := manager.GetByID("b"); saved.Metadata["refresh_token"] != "rotated" {
		t.Fatal("the rotated refresh token was not kept")
	}
}

func TestKiroCountsTokens(t *testing.T) {
	req, opts := kiroRequest("claude", kiroHello)
	resp, err := NewKiroExecutor(&config.Config{}).CountTokens(context.Background(), nil, req, opts)
	if err != nil || gjson.GetBytes(resp.Payload, "input_tokens").Int() < 1 {
		t.Fatalf("%v %s", err, resp.Payload)
	}
}
