package auth

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"strings"
	"time"

	kiroauth "github.com/router-for-me/CLIProxyAPI/v7/internal/auth/kiro"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/browser"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

var kiroRefreshLead = 10 * time.Minute

// KiroAuthenticator signs in with AWS (Builder ID or Identity Center), Google or GitHub.
type KiroAuthenticator struct{}

func NewKiroAuthenticator() Authenticator { return KiroAuthenticator{} }

func (KiroAuthenticator) Provider() string { return "kiro" }

func (KiroAuthenticator) RefreshLead() *time.Duration { return &kiroRefreshLead }

func (a KiroAuthenticator) Login(ctx context.Context, cfg *config.Config, opts *LoginOptions) (*coreauth.Auth, error) {
	if opts == nil {
		opts = &LoginOptions{}
	}
	client := kiroauth.NewClient(cfg, "")
	var login *kiroauth.DeviceLogin
	var err error
	switch strings.ToLower(opts.Metadata["provider"]) {
	case "", "aws":
		login, err = client.StartAWS(ctx, opts.Metadata["region"], opts.Metadata["start_url"])
	case "google":
		login, err = client.StartSocial(ctx, "Google")
	case "github":
		login, err = client.StartSocial(ctx, "Github")
	default:
		err = errors.New("choose aws, google or github")
	}
	if err != nil {
		return nil, fmt.Errorf("kiro: %w", err)
	}
	fmt.Printf("\nOpen this address in a browser on any device:\n%s\n", login.URL)
	if login.UserCode != "" {
		fmt.Printf("Code: %s\n", login.UserCode)
	}
	if !opts.NoBrowser && browser.IsAvailable() {
		_ = browser.OpenURL(login.URL)
	}
	fmt.Println("\nWaiting for approval...")
	record, err := client.Wait(ctx, login)
	if err != nil {
		return nil, fmt.Errorf("kiro: %w", err)
	}
	identity := kiroauth.Value(record, "client_id", "refresh_token")
	fileName := fmt.Sprintf("kiro-account-%x.json", sha256.Sum256([]byte(identity)))
	return &coreauth.Auth{
		ID: fileName, FileName: fileName, Provider: a.Provider(),
		Label: "Kiro " + kiroauth.Value(record, "provider"), Metadata: record,
	}, nil
}
