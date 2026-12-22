package management

import (
	"net/url"
	"strings"

	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

var googleHosts = []string{
	"cloudcode-pa.googleapis.com", "daily-cloudcode-pa.googleapis.com", "daily-cloudcode-pa.sandbox.googleapis.com",
	"cloudresourcemanager.googleapis.com", "serviceusage.googleapis.com", "www.googleapis.com",
}

// providerHosts lists where each provider's credentials may be sent by /api-call.
var providerHosts = map[string][]string{
	"claude":      {"api.anthropic.com"},
	"codex":       {"chatgpt.com", "api.openai.com"},
	"gemini":      {"generativelanguage.googleapis.com"},
	"gemini-cli":  googleHosts,
	"antigravity": googleHosts,
	"vertex":      {"aiplatform.googleapis.com"},
	"xai":         {"api.x.ai"},
	"kimi":        {"api.kimi.com"},
}

// apiCallAllowed reports whether /api-call may send this account's credential to the
// address: its provider's own hosts, or the base URL saved with it. Without an account no
// credential is added, and any provider's host will do.
func apiCallAllowed(auth *coreauth.Auth, target *url.URL) bool {
	if target.User != nil {
		return false
	}
	host := strings.ToLower(target.Hostname())
	onHTTPS := target.Scheme == "https" && (target.Port() == "" || target.Port() == "443")
	if auth == nil {
		for _, hosts := range providerHosts {
			if onHTTPS && hostListed(host, hosts) {
				return true
			}
		}
		return false
	}
	if onHTTPS && hostListed(host, providerHosts[strings.ToLower(strings.TrimSpace(auth.Provider))]) {
		return true
	}
	saved, err := url.Parse(strings.TrimSpace(authAttribute(auth, "base_url")))
	return err == nil && saved.Host != "" && saved.Scheme == target.Scheme && strings.EqualFold(saved.Host, target.Host)
}

func hostListed(host string, hosts []string) bool {
	for _, known := range hosts {
		// Vertex uses one host per region, such as us-central1-aiplatform.googleapis.com.
		if host == known || (known == "aiplatform.googleapis.com" && strings.HasSuffix(host, "-"+known)) {
			return true
		}
	}
	return false
}
