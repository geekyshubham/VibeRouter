package management

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

func syncHandler(t *testing.T) (*Handler, string) {
	t.Helper()
	dir := t.TempDir()
	return NewHandlerWithoutConfigFilePath(&config.Config{AuthDir: dir}, coreauth.NewManager(nil, nil, nil)), dir
}

func TestSyncedAccountsAreSavedOnlyOverTheVersionThatWasRead(t *testing.T) {
	h, dir := syncHandler(t)
	put := func(seen, token string) *httptest.ResponseRecorder {
		return call(t, h.PutSyncAccount, http.MethodPut, "",
			`{"name":"a.json","seen":"`+seen+`","content":{"type":"codex","email":"a@example.com","access_token":"`+token+`"}}`)
	}
	added := put("", "one")
	if added.Code != http.StatusOK {
		t.Fatalf("%d %s", added.Code, added.Body)
	}
	first, _ := decode(t, added.Body.Bytes())["digest"].(string)
	if again := put("", "two"); again.Code != http.StatusConflict {
		t.Errorf("a new account replaced one that exists: %d", again.Code)
	}
	if next := put(first, "two"); next.Code != http.StatusOK {
		t.Fatalf("%d %s", next.Code, next.Body)
	}
	if stale := put(first, "three"); stale.Code != http.StatusConflict {
		t.Errorf("an old version replaced a newer one: %d", stale.Code)
	}
	auth, ok := h.authManager.GetByID("a.json")
	if !ok || auth.Metadata["access_token"] != "two" {
		t.Errorf("the account in use is %+v", auth)
	}
	if info, err := os.Stat(filepath.Join(dir, "a.json")); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("%v %v", info, err)
	}

	listed := decode(t, call(t, h.GetSyncAccounts, http.MethodGet, "", "").Body.Bytes())
	accounts, _ := listed["accounts"].([]any)
	if len(accounts) != 1 {
		t.Fatalf("%v", listed)
	}
	one, _ := accounts[0].(map[string]any)
	content, _ := one["content"].(map[string]any)
	if one["name"] != "a.json" || content["access_token"] != "two" || one["digest"] == first {
		t.Errorf("%v", one)
	}
}

func TestSyncRefusesNamesOutsideTheFolderAndOtherContents(t *testing.T) {
	h, _ := syncHandler(t)
	for _, body := range []string{
		`{"name":"../a.json","content":{"type":"codex"}}`, `{"name":".a.json","content":{"type":"codex"}}`,
		`{"name":"a.txt","content":{"type":"codex"}}`, `{"name":"a.json","content":{}}`, `{"name":"a.json","content":[]}`, `{}`,
	} {
		if rec := call(t, h.PutSyncAccount, http.MethodPut, "", body); rec.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", body, rec.Code)
		}
	}
}

func TestWebPagesCannotReadSignIns(t *testing.T) {
	h, _ := syncHandler(t)
	for _, header := range []string{"Origin", "Sec-Fetch-Site"} {
		request := httptest.NewRequest(http.MethodGet, "/x", nil)
		request.Header.Set(header, "https://viberouter.example")
		if rec := callWith(t, h.GetSyncAccounts, request); rec.Code != http.StatusForbidden {
			t.Errorf("%s: %d", header, rec.Code)
		}
	}
	session := func(next gin.HandlerFunc) gin.HandlerFunc {
		return func(c *gin.Context) { c.Set(consoleSessionContextKey, true); next(c) }
	}
	if rec := call(t, session(h.GetSyncAccounts), http.MethodGet, "", ""); rec.Code != http.StatusForbidden {
		t.Errorf("read by a session: %d", rec.Code)
	}
	if rec := call(t, session(h.PutSyncAccount), http.MethodPut, "", `{}`); rec.Code != http.StatusForbidden {
		t.Errorf("written by a session: %d", rec.Code)
	}
}

func TestADamagedAccountIsNotReportedAsRemoved(t *testing.T) {
	h, dir := syncHandler(t)
	if err := os.WriteFile(filepath.Join(dir, "a.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if rec := call(t, h.GetSyncAccounts, http.MethodGet, "", ""); rec.Code != http.StatusInternalServerError {
		t.Errorf("%d %s", rec.Code, rec.Body)
	}
}

func TestDigestIgnoresLayout(t *testing.T) {
	a, _ := contentDigest([]byte(`{"a":1,"b":12345678901234567890}`))
	b, _ := contentDigest([]byte("{ \"b\": 12345678901234567890,\n\"a\": 1 }"))
	c, _ := contentDigest([]byte(`{"a":1,"b":12345678901234567891}`))
	if a != b || a == c || len(a) != 64 || strings.ToLower(a) != a {
		t.Error(a, b, c)
	}
}

func TestLimitChecksDoNotRenewRightAfterTheStart(t *testing.T) {
	h, _ := syncHandler(t)
	h.authManager.HoldRenewals(time.Hour)
	if err := h.limitRenew(t.Context(), "missing"); err == nil || !strings.Contains(err.Error(), "just started") {
		t.Errorf("%v", err)
	}
}

func TestProviderKeysAreAddedOnceAndRemovedByDigest(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.yaml")
	if err := os.WriteFile(path, []byte("port: 1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	h := NewHandler(&config.Config{AuthDir: t.TempDir()}, path, coreauth.NewManager(nil, nil, nil))
	add := func(key string) {
		t.Helper()
		body := `{"name":"example","base-url":"https://api.example.com/v1","api-key":"` + key + `","models":[{"name":"m"}]}`
		if rec := call(t, h.PostSyncProviderKey, http.MethodPost, "", body); rec.Code != http.StatusOK {
			t.Fatalf("%d %s", rec.Code, rec.Body)
		}
	}
	add("made-up-one")
	add("made-up-two")
	add("made-up-two")
	if keys := h.syncedProviderKeys(); len(h.cfg.OpenAICompatibility) != 1 || len(keys) != 2 || keys[0].Digest != keyDigest("made-up-one") {
		t.Fatalf("%+v", h.cfg.OpenAICompatibility)
	}
	elsewhere := `{"name":"example","base-url":"https://other.example.com/v1","api-key":"made-up-three","models":[{"name":"m"}]}`
	if rec := call(t, h.PostSyncProviderKey, http.MethodPost, "", elsewhere); rec.Code != http.StatusConflict || len(h.syncedProviderKeys()) != 2 {
		t.Errorf("a key was added for another address: %d %s", rec.Code, rec.Body)
	}
	listed := call(t, h.GetSyncAccounts, http.MethodGet, "", "").Body.String()
	if strings.Contains(listed, "made-up") || !strings.Contains(listed, keyDigest("made-up-two")) {
		t.Errorf("%s", listed)
	}
	rec := call(t, h.DeleteSyncProviderKey, http.MethodDelete, "", `{"provider":"example","digest":"`+keyDigest("made-up-one")+`"}`)
	left := h.cfg.OpenAICompatibility[0].APIKeyEntries
	if rec.Code != http.StatusOK || len(left) != 1 || left[0].APIKey != "made-up-two" {
		t.Errorf("%d %+v", rec.Code, left)
	}
}
