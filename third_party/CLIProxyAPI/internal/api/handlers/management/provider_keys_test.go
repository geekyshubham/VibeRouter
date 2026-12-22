package management

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
)

const (
	keyOne = "sk-test-0000000000000001"
	keyTwo = "sk-test-0000000000000002"
)

func call(t *testing.T, handler gin.HandlerFunc, method, query, body string) *httptest.ResponseRecorder {
	t.Helper()
	return callWith(t, handler, httptest.NewRequest(method, "/v0/management/x"+query, strings.NewReader(body)))
}

func callWithParam(t *testing.T, handler gin.HandlerFunc, name, value string) *httptest.ResponseRecorder {
	t.Helper()
	return callWith(t, handler, httptest.NewRequest(http.MethodGet, "/v0/management/x", nil), gin.Param{Key: name, Value: value})
}

func callWith(t *testing.T, handler gin.HandlerFunc, request *http.Request, params ...gin.Param) *httptest.ResponseRecorder {
	t.Helper()
	gin.SetMode(gin.TestMode)
	rec := httptest.NewRecorder()
	c, _ := gin.CreateTestContext(rec)
	c.Request, c.Params = request, params
	c.Request.RemoteAddr = "127.0.0.1:50000"
	handler(c)
	if rec.Code >= 400 {
		assertPlainError(t, rec)
	}
	return rec
}

// assertPlainError checks the shape every management error has.
func assertPlainError(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	var body map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("error is not JSON: %q", rec.Body.String())
	}
	message, _ := body["error"].(string)
	if len(body) != 1 || message == "" || !strings.HasSuffix(message, ".") || strings.ToUpper(message[:1]) != message[:1] {
		t.Fatalf("error is not one plain sentence: %s", rec.Body.String())
	}
}

func newKeyHandler(t *testing.T, cfg *config.Config) *Handler {
	return &Handler{cfg: cfg, configFilePath: writeTestConfigFile(t)}
}

func TestPostAppendsAndKeepsOtherEntries(t *testing.T) {
	h := newKeyHandler(t, &config.Config{ClaudeKey: []config.ClaudeKey{
		{APIKey: keyOne, Prefix: "team", Models: []config.ClaudeModel{{Name: "a", Alias: "b"}}},
	}})
	if rec := call(t, h.PostClaudeKey, http.MethodPost, "", `{"api-key":" `+keyTwo+` "}`); rec.Code != http.StatusOK {
		t.Fatalf("post: %d %s", rec.Code, rec.Body)
	}
	if len(h.cfg.ClaudeKey) != 2 || h.cfg.ClaudeKey[0].Prefix != "team" || len(h.cfg.ClaudeKey[0].Models) != 1 || h.cfg.ClaudeKey[1].APIKey != keyTwo {
		t.Fatalf("entries = %+v", h.cfg.ClaudeKey)
	}
	saved, err := config.LoadConfig(h.configFilePath)
	if err != nil || len(saved.ClaudeKey) != 2 {
		t.Fatalf("saved = %+v, %v", saved, err)
	}
	for _, body := range []string{`{"api-key":""}`, `{}`, `[]`, `{"api-key":"` + keyTwo + `"}`, `{"api-key":"viberouter-kiro"}`} {
		if rec := call(t, h.PostClaudeKey, http.MethodPost, "", body); rec.Code != http.StatusBadRequest {
			t.Errorf("post %s: %d, want 400", body, rec.Code)
		}
	}
	if len(h.cfg.ClaudeKey) != 2 {
		t.Fatalf("a refused entry was saved: %+v", h.cfg.ClaudeKey)
	}
}

func TestCodexKeyWithoutBaseURLUsesOpenAI(t *testing.T) {
	h := newKeyHandler(t, &config.Config{})
	if rec := call(t, h.PostCodexKey, http.MethodPost, "", `{"api-key":"`+keyOne+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("post: %d %s", rec.Code, rec.Body)
	}
	saved, err := config.LoadConfig(h.configFilePath)
	if err != nil || len(saved.CodexKey) != 1 || saved.CodexKey[0].BaseURL != "https://api.openai.com/v1" {
		t.Fatalf("saved = %+v, %v", saved.CodexKey, err)
	}
	if rec := call(t, h.PutCodexKeys, http.MethodPut, "", `[{"api-key":""}]`); rec.Code != http.StatusBadRequest || len(h.cfg.CodexKey) != 1 {
		t.Fatalf("an entry that would be dropped: %d, %+v", rec.Code, h.cfg.CodexKey)
	}
}

func TestDuplicateEntriesAreRefusedNotDropped(t *testing.T) {
	h := newKeyHandler(t, &config.Config{})
	body := `[{"api-key":"` + keyOne + `"},{"api-key":"` + keyOne + `"}]`
	if rec := call(t, h.PutGeminiKeys, http.MethodPut, "", body); rec.Code != http.StatusBadRequest || len(h.cfg.GeminiKey) != 0 {
		t.Fatalf("put: %d %+v", rec.Code, h.cfg.GeminiKey)
	}
	if rec := call(t, h.PutGeminiKeys, http.MethodPut, "", `null`); rec.Code != http.StatusBadRequest {
		t.Fatalf("null must not clear the list: %d", rec.Code)
	}
}

func TestKiroBridgeIsHiddenAndSurvivesEveryWrite(t *testing.T) {
	bridge := config.ClaudeKey{APIKey: kiroBridgeAPIKey, BaseURL: "http://127.0.0.1:8317"}
	h := newKeyHandler(t, &config.Config{ClaudeKey: []config.ClaudeKey{bridge, {APIKey: keyOne}}})
	hasBridge := func(step string) {
		t.Helper()
		count := 0
		for _, entry := range h.cfg.ClaudeKey {
			if entry.APIKey == kiroBridgeAPIKey && entry.BaseURL == bridge.BaseURL {
				count++
			}
		}
		if count != 1 {
			t.Fatalf("after %s: %d bridge entries", step, count)
		}
		for _, get := range []gin.HandlerFunc{h.GetClaudeKeys, h.GetConfig} {
			if body := call(t, get, http.MethodGet, "", "").Body.String(); strings.Contains(body, "8317") {
				t.Fatalf("after %s the bridge is listed: %s", step, body)
			}
		}
	}
	hasBridge("start")
	call(t, h.PatchClaudeKey, http.MethodPatch, "", `{"index":0,"value":{"prefix":"team"}}`)
	hasBridge("patch")
	call(t, h.PostClaudeKey, http.MethodPost, "", `{"api-key":"`+keyTwo+`"}`)
	hasBridge("post")
	call(t, h.DeleteClaudeKey, http.MethodDelete, "?index=0", "")
	hasBridge("delete")
	if own, _ := claudeKeyList.split(h.cfg.ClaudeKey); len(own) != 1 || own[0].APIKey != keyTwo {
		t.Fatalf("index did not skip the bridge: %+v", own)
	}
	call(t, h.PutClaudeKeys, http.MethodPut, "", `[]`)
	hasBridge("put")
	if len(h.cfg.ClaudeKey) != 1 {
		t.Fatalf("put did not clear the user's keys: %+v", h.cfg.ClaudeKey)
	}
}

func TestKeysAreMaskedAndMaskedKeysStillWork(t *testing.T) {
	h := newKeyHandler(t, &config.Config{
		GeminiKey: []config.GeminiKey{{APIKey: keyOne, Headers: map[string]string{"Authorization": "Bearer " + keyTwo, "X-Team": "blue"}}},
		OpenAICompatibility: []config.OpenAICompatibility{{
			Name: "acme", BaseURL: "https://api.example.com", APIKeyEntries: []config.OpenAICompatibilityAPIKey{{APIKey: keyTwo}},
		}},
		AmpCode: config.AmpCode{UpstreamAPIKey: keyTwo},
	})
	for name, get := range map[string]gin.HandlerFunc{"list": h.GetGeminiKeys, "config": h.GetConfig, "compat": h.GetOpenAICompat, "amp": h.GetAmpCode} {
		if body := call(t, get, http.MethodGet, "", "").Body.String(); strings.Contains(body, keyOne) || strings.Contains(body, keyTwo) {
			t.Errorf("%s shows a full key: %s", name, body)
		}
	}

	list, _ := json.Marshal(h.geminiKeysWithAuthIndex())
	if rec := call(t, h.PutGeminiKeys, http.MethodPut, "", string(list)); rec.Code != http.StatusOK {
		t.Fatalf("put back: %d %s", rec.Code, rec.Body)
	}
	if got := h.cfg.GeminiKey[0]; got.APIKey != keyOne || got.Headers["Authorization"] != "Bearer "+keyTwo || got.Headers["X-Team"] != "blue" {
		t.Fatalf("saving a masked list changed it: %+v", got)
	}
	compat, _ := json.Marshal(h.openAICompatibilityWithAuthIndex())
	if call(t, h.PutOpenAICompat, http.MethodPut, "", string(compat)); h.cfg.OpenAICompatibility[0].APIKeyEntries[0].APIKey != keyTwo {
		t.Fatalf("saving a masked provider changed it: %+v", h.cfg.OpenAICompatibility)
	}
	if rec := call(t, h.PostGeminiKey, http.MethodPost, "", `{"api-key":"sk-o...ther"}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("an unknown masked key was saved: %d", rec.Code)
	}
	if rec := call(t, h.DeleteGeminiKey, http.MethodDelete, "?api-key="+maskSecret(keyOne), ""); rec.Code != http.StatusOK || len(h.cfg.GeminiKey) != 0 {
		t.Fatalf("delete by masked key: %d %+v", rec.Code, h.cfg.GeminiKey)
	}
}

func TestFailedSaveKeepsTheOldKeys(t *testing.T) {
	h := &Handler{cfg: &config.Config{ClaudeKey: []config.ClaudeKey{{APIKey: keyOne}}}, configFilePath: t.TempDir() + "/missing/config.yaml"}
	if rec := call(t, h.PutClaudeKeys, http.MethodPut, "", `[]`); rec.Code != http.StatusInternalServerError || len(h.cfg.ClaudeKey) != 1 {
		t.Fatalf("put: %d %+v", rec.Code, h.cfg.ClaudeKey)
	}
}

func TestAMaskedKeyIsNotSentToAnotherAddress(t *testing.T) {
	h := newKeyHandler(t, &config.Config{
		ClaudeKey: []config.ClaudeKey{{APIKey: keyOne, BaseURL: "https://a.example.com", Headers: map[string]string{"X-Token": keyTwo}}},
		OpenAICompatibility: []config.OpenAICompatibility{{
			Name: "acme", BaseURL: "https://a.example.com", APIKeyEntries: []config.OpenAICompatibilityAPIKey{{APIKey: keyOne}},
		}},
	})
	move := `{"index":0,"value":{"base-url":"https://b.example.com"}}`
	masked := maskSecret(keyOne)
	for name, rec := range map[string]*httptest.ResponseRecorder{
		"patch":        call(t, h.PatchClaudeKey, http.MethodPatch, "", move),
		"put":          call(t, h.PutClaudeKeys, http.MethodPut, "", `[{"api-key":"`+masked+`","base-url":"https://b.example.com"}]`),
		"compat patch": call(t, h.PatchOpenAICompat, http.MethodPatch, "", move),
		"compat put":   call(t, h.PutOpenAICompat, http.MethodPut, "", `[{"name":"acme","base-url":"https://b.example.com","api-key-entries":[{"api-key":"`+masked+`"}]}]`),
		"bridge":       call(t, h.PatchClaudeKey, http.MethodPatch, "", `{"index":0,"value":{"api-key":"viberouter-kiro"}}`),
	} {
		if rec.Code != http.StatusBadRequest {
			t.Errorf("%s: %d, want 400", name, rec.Code)
		}
	}
	if rec := call(t, h.PatchClaudeKey, http.MethodPatch, "", `{"match":"`+masked+`","value":{"prefix":"team"}}`); rec.Code != http.StatusOK {
		t.Fatalf("patch: %d %s", rec.Code, rec.Body)
	}
	if got := h.cfg.ClaudeKey[0]; got.APIKey != keyOne || got.Headers["X-Token"] != keyTwo || got.Prefix != "team" {
		t.Fatalf("patch changed the secrets: %+v", got)
	}
}

func TestChangingTheAmpAddressForgetsItsKeys(t *testing.T) {
	h := newKeyHandler(t, &config.Config{AmpCode: config.AmpCode{
		UpstreamURL: "https://a.example.com", UpstreamAPIKey: keyOne,
		UpstreamAPIKeys: []config.AmpUpstreamAPIKeyEntry{{UpstreamAPIKey: keyTwo}},
	}})
	if call(t, h.PutAmpUpstreamURL, http.MethodPut, "", `{"value":"https://a.example.com"}`); h.cfg.AmpCode.UpstreamAPIKey != keyOne {
		t.Fatal("saving the same address lost the key")
	}
	call(t, h.PutAmpUpstreamURL, http.MethodPut, "", `{"value":"https://b.example.com"}`)
	saved, err := config.LoadConfig(h.configFilePath)
	if err != nil {
		t.Fatal(err)
	}
	for name, amp := range map[string]config.AmpCode{"memory": h.cfg.AmpCode, "file": saved.AmpCode} {
		if amp.UpstreamURL != "https://b.example.com" || amp.UpstreamAPIKey != "" || len(amp.UpstreamAPIKeys) != 0 {
			t.Fatalf("%s: the keys would be sent to the new address: %+v", name, amp)
		}
	}
}

func TestRemovedSecretsLeaveTheConfigFile(t *testing.T) {
	h := newKeyHandler(t, &config.Config{ClaudeKey: []config.ClaudeKey{
		{APIKey: keyOne, BaseURL: "https://a.example.com", Headers: map[string]string{"X-Token": keyTwo, "X-Team": "blue"}},
	}})
	saved, _ := json.Marshal(h.claudeKeysWithAuthIndex())
	call(t, h.PutClaudeKeys, http.MethodPut, "", string(saved))
	if rec := call(t, h.PatchClaudeKey, http.MethodPatch, "", `{"index":0,"value":{"api-key":"`+keyOne+`","base-url":"https://b.example.com","headers":{"X-Team":"blue"}}}`); rec.Code != http.StatusOK {
		t.Fatalf("patch: %d %s", rec.Code, rec.Body)
	}
	if data, _ := os.ReadFile(h.configFilePath); strings.Contains(string(data), keyTwo) {
		t.Fatalf("the removed header is still in the file:\n%s", data)
	}
	call(t, h.DeleteClaudeKey, http.MethodDelete, "?index=0", "")
	if data, _ := os.ReadFile(h.configFilePath); strings.Contains(string(data), keyOne) {
		t.Fatalf("the removed key is still in the file:\n%s", data)
	}
}
