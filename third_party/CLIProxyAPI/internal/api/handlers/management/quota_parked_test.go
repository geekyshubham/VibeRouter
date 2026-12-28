package management

import (
	"testing"

	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

func TestOnlyAMacLeavesASignInToClaudeCode(t *testing.T) {
	parked := &coreauth.Auth{Metadata: map[string]any{"viberouter_parked_refresh_token": "made-up"}}
	if !leftToClaudeCode(parked, "darwin") || leftToClaudeCode(parked, "linux") || leftToClaudeCode(&coreauth.Auth{}, "darwin") {
		t.Error("the sign-in is renewed by the wrong program")
	}
}
