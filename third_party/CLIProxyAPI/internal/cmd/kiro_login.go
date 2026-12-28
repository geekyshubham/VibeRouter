package cmd

import (
	"context"
	"fmt"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	sdkAuth "github.com/router-for-me/CLIProxyAPI/v7/sdk/auth"
	log "github.com/sirupsen/logrus"
)

// DoKiroLogin signs in to Kiro with a device code and saves the account.
func DoKiroLogin(cfg *config.Config, options *LoginOptions, provider, region, startURL string) {
	if options == nil {
		options = &LoginOptions{}
	}
	_, savedPath, err := newAuthManager().Login(context.Background(), "kiro", cfg, &sdkAuth.LoginOptions{
		NoBrowser: options.NoBrowser,
		Metadata:  map[string]string{"provider": provider, "region": region, "start_url": startURL},
		Prompt:    options.Prompt,
	})
	if err != nil {
		log.Errorf("Kiro sign-in failed: %v", err)
		return
	}
	fmt.Printf("Kiro account saved to %s\n", savedPath)
}
