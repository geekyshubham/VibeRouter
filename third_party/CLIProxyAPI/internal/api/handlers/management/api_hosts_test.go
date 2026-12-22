package management

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

func TestAPICallAllowed(t *testing.T) {
	claude := &coreauth.Auth{Provider: "claude"}
	custom := &coreauth.Auth{Provider: "acme", Attributes: map[string]string{"base_url": "http://127.0.0.1:9000/v1"}}
	for _, tc := range []struct {
		auth *coreauth.Auth
		url  string
		want bool
	}{
		{claude, "https://api.anthropic.com/v1/models", true},
		{claude, "http://api.anthropic.com/v1/models", false},
		{claude, "https://api.anthropic.com.example.com/", false},
		{claude, "https://api.anthropic.com@example.com/", false},
		{claude, "https://api.x.ai/v1/models", false},
		{claude, "https://example.com/", false},
		{&coreauth.Auth{Provider: "vertex"}, "https://us-central1-aiplatform.googleapis.com/v1", true},
		{&coreauth.Auth{Provider: "vertex"}, "https://example-aiplatform.googleapis.com.example.com/", false},
		{custom, "http://127.0.0.1:9000/v1/models", true},
		{custom, "http://127.0.0.1:9001/v1/models", false},
		{nil, "https://api.x.ai/v1/models", true},
		{nil, "http://169.254.169.254/latest", false},
	} {
		target, err := url.Parse(tc.url)
		if err != nil {
			t.Fatal(err)
		}
		if got := apiCallAllowed(tc.auth, target); got != tc.want {
			t.Errorf("%s: allowed = %v, want %v", tc.url, got, tc.want)
		}
	}
}

func TestAPICallKeepsTheTokenAtTheProvider(t *testing.T) {
	var elsewhere int
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { elsewhere++ }))
	defer other.Close()
	provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host == "forged.example.com" {
			t.Error("the caller could change the Host header")
		}
		http.Redirect(w, r, other.URL, http.StatusFound)
	}))
	defer provider.Close()

	manager := coreauth.NewManager(nil, nil, nil)
	auth := &coreauth.Auth{ID: "a", Provider: "acme", Attributes: map[string]string{"base_url": provider.URL, "api_key": "synthetic"}}
	registered, err := manager.Register(context.Background(), auth)
	if err != nil {
		t.Fatal(err)
	}
	h := &Handler{cfg: &config.Config{}, authManager: manager}
	body := func(target string) string {
		return `{"auth_index":"` + registered.EnsureIndex() + `","method":"GET","url":"` + target + `","header":{"Authorization":"Bearer $TOKEN$","Host":"forged.example.com"}}`
	}
	if rec := call(t, h.APICall, http.MethodPost, "", body(provider.URL)); rec.Code != http.StatusOK {
		t.Fatalf("provider: %d %s", rec.Code, rec.Body)
	}
	if rec := call(t, h.APICall, http.MethodPost, "", body(other.URL)); rec.Code != http.StatusBadRequest {
		t.Fatalf("another host: %d", rec.Code)
	}
	if elsewhere != 0 {
		t.Fatal("the request left the provider's host")
	}
}
