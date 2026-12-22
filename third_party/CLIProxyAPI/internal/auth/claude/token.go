// Package claude provides authentication and token management functionality
// for Anthropic's Claude AI services. It handles OAuth2 token storage, serialization,
// and retrieval for maintaining authenticated sessions with the Claude API.
package claude

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/misc"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/privatefile"
)

// ClaudeTokenStorage stores OAuth2 token information for Anthropic Claude API authentication.
// It maintains compatibility with the existing auth system while adding Claude-specific fields
// for managing access tokens, refresh tokens, and user account information.
type ClaudeTokenStorage struct {
	// IDToken is the JWT ID token containing user claims and identity information.
	IDToken string `json:"id_token"`

	// AccessToken is the OAuth2 access token used for authenticating API requests.
	AccessToken string `json:"access_token"`

	// RefreshToken is used to obtain new access tokens when the current one expires.
	RefreshToken string `json:"refresh_token"`

	// LastRefresh is the timestamp of the last token refresh operation.
	LastRefresh string `json:"last_refresh"`

	// Email is the Anthropic account email address associated with this token.
	Email string `json:"email"`

	// AccountUUID and OrganizationUUID tell apart logins that share an email.
	AccountUUID      string `json:"account_uuid,omitempty"`
	OrganizationUUID string `json:"organization_uuid,omitempty"`

	// Type indicates the authentication provider type, always "claude" for this storage.
	Type string `json:"type"`

	// Expire is the timestamp when the current access token expires.
	Expire string `json:"expired"`

	// Metadata holds arbitrary key-value pairs injected via hooks.
	// It is not exported to JSON directly to allow flattening during serialization.
	Metadata map[string]any `json:"-"`
}

// SetMetadata allows external callers to inject metadata into the storage before saving.
func (ts *ClaudeTokenStorage) SetMetadata(meta map[string]any) {
	ts.Metadata = meta
}

// FileName returns the file in authDir that this login belongs in: the one that already holds it,
// or a new one when the usual name holds another organization of the same person.
func (ts *ClaudeTokenStorage) FileName(authDir string) string {
	usual := fmt.Sprintf("claude-%s.json", ts.Email)
	if ts.OrganizationUUID == "" {
		return usual
	}
	files, _ := filepath.Glob(filepath.Join(authDir, "claude-*.json"))
	taken := false
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			continue
		}
		var saved struct {
			Email            string `json:"email"`
			OrganizationUUID string `json:"organization_uuid"`
		}
		if json.Unmarshal(data, &saved) != nil {
			continue
		}
		if saved.Email == ts.Email && saved.OrganizationUUID == ts.OrganizationUUID {
			return filepath.Base(file)
		}
		// A file from before organizations were saved is taken over by the next sign-in, as always.
		taken = taken || filepath.Base(file) == usual && saved.OrganizationUUID != ""
	}
	if taken {
		return fmt.Sprintf("claude-%s-%.8s.json", ts.Email, ts.OrganizationUUID)
	}
	return usual
}

// SaveTokenToFile serializes the Claude token storage to a JSON file.
// This method creates the necessary directory structure and writes the token
// data in JSON format to the specified file path for persistent storage.
// It merges any injected metadata into the top-level JSON object.
//
// Parameters:
//   - authFilePath: The full path where the token file should be saved
//
// Returns:
//   - error: An error if the operation fails, nil otherwise
func (ts *ClaudeTokenStorage) SaveTokenToFile(authFilePath string) error {
	misc.LogSavingCredentials(authFilePath)
	ts.Type = "claude"

	// Merge metadata using helper
	data, errMerge := misc.MergeMetadata(ts, ts.Metadata)
	if errMerge != nil {
		return fmt.Errorf("failed to merge metadata: %w", errMerge)
	}
	if err := privatefile.WriteJSON(authFilePath, data); err != nil {
		return fmt.Errorf("failed to write token to file: %w", err)
	}
	return nil
}
