package auth

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/auth/codex"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/browser"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/util"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	log "github.com/sirupsen/logrus"
)

const (
	codexLoginModeMetadataKey             = "codex_login_mode"
	codexLoginModeDevice                  = "device"
	codexDeviceUserCodeURL                = "https://auth.openai.com/api/accounts/deviceauth/usercode"
	codexDeviceTokenURL                   = "https://auth.openai.com/api/accounts/deviceauth/token"
	codexDeviceVerificationURL            = "https://auth.openai.com/codex/device"
	codexDeviceTokenExchangeRedirectURI   = "https://auth.openai.com/deviceauth/callback"
	codexDeviceTimeout                    = 15 * time.Minute
	codexDeviceRequestTimeout             = 30 * time.Second
	codexDeviceDefaultPollIntervalSeconds = 5
)

type codexDeviceUserCodeRequest struct {
	ClientID string `json:"client_id"`
}

type codexDeviceUserCodeResponse struct {
	DeviceAuthID string          `json:"device_auth_id"`
	UserCode     string          `json:"user_code"`
	UserCodeAlt  string          `json:"usercode"`
	Interval     json.RawMessage `json:"interval"`
}

type codexDeviceTokenRequest struct {
	DeviceAuthID string `json:"device_auth_id"`
	UserCode     string `json:"user_code"`
}

type codexDeviceTokenResponse struct {
	AuthorizationCode string `json:"authorization_code"`
	CodeVerifier      string `json:"code_verifier"`
	CodeChallenge     string `json:"code_challenge"`
}

func shouldUseCodexDeviceFlow(opts *LoginOptions) bool {
	if opts == nil || opts.Metadata == nil {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(opts.Metadata[codexLoginModeMetadataKey]), codexLoginModeDevice)
}

func (a *CodexAuthenticator) loginWithDeviceFlow(ctx context.Context, cfg *config.Config, opts *LoginOptions) (*coreauth.Auth, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	login, err := a.StartDevice(ctx, cfg)
	if err != nil {
		return nil, err
	}

	fmt.Println("Starting Codex device authentication...")
	fmt.Printf("Codex device URL: %s\n", login.URL)
	fmt.Printf("Codex device code: %s\n", login.UserCode)

	if !opts.NoBrowser {
		if !browser.IsAvailable() {
			log.Warn("No browser available; please open the device URL manually")
		} else if errOpen := browser.OpenURL(login.URL); errOpen != nil {
			log.Warnf("Failed to open browser automatically: %v", errOpen)
		}
	}

	record, err := a.WaitDevice(ctx, cfg, login)
	if err != nil {
		return nil, err
	}
	fmt.Println("Codex authentication successful")
	return record, nil
}

// CodexDeviceLogin is a sign-in waiting for its code to be entered in a browser on any computer.
type CodexDeviceLogin struct {
	URL      string
	UserCode string
	Expires  time.Time

	deviceAuthID string
	interval     time.Duration
}

// StartDevice asks OpenAI for a code. It prints nothing and opens no browser.
func (a *CodexAuthenticator) StartDevice(ctx context.Context, cfg *config.Config) (*CodexDeviceLogin, error) {
	answer, err := requestCodexDeviceUserCode(ctx, util.SetProxy(&cfg.SDKConfig, &http.Client{Timeout: codexDeviceRequestTimeout}))
	if err != nil {
		return nil, err
	}
	code := strings.TrimSpace(answer.UserCode)
	if code == "" {
		code = strings.TrimSpace(answer.UserCodeAlt)
	}
	id := strings.TrimSpace(answer.DeviceAuthID)
	if code == "" || id == "" {
		return nil, fmt.Errorf("codex device flow did not return required fields")
	}
	return &CodexDeviceLogin{
		URL: codexDeviceVerificationURL, UserCode: code, Expires: time.Now().Add(codexDeviceTimeout),
		deviceAuthID: id, interval: parseCodexDevicePollInterval(answer.Interval),
	}, nil
}

// WaitDevice waits until the code was entered and returns the account to save.
func (a *CodexAuthenticator) WaitDevice(ctx context.Context, cfg *config.Config, login *CodexDeviceLogin) (*coreauth.Auth, error) {
	client := util.SetProxy(&cfg.SDKConfig, &http.Client{Timeout: codexDeviceRequestTimeout})
	tokenResp, err := pollCodexDeviceToken(ctx, client, login)
	if err != nil {
		return nil, err
	}

	authCode := strings.TrimSpace(tokenResp.AuthorizationCode)
	codeVerifier := strings.TrimSpace(tokenResp.CodeVerifier)
	codeChallenge := strings.TrimSpace(tokenResp.CodeChallenge)
	if authCode == "" || codeVerifier == "" || codeChallenge == "" {
		return nil, fmt.Errorf("codex device flow token response missing required fields")
	}

	authSvc := codex.NewCodexAuth(cfg)
	authBundle, err := authSvc.ExchangeCodeForTokensWithRedirect(
		ctx,
		authCode,
		codexDeviceTokenExchangeRedirectURI,
		&codex.PKCECodes{
			CodeVerifier:  codeVerifier,
			CodeChallenge: codeChallenge,
		},
	)
	if err != nil {
		return nil, codex.NewAuthenticationError(codex.ErrCodeExchangeFailed, err)
	}

	return a.buildAuthRecord(authSvc, authBundle)
}

func requestCodexDeviceUserCode(ctx context.Context, client *http.Client) (*codexDeviceUserCodeResponse, error) {
	body, err := json.Marshal(codexDeviceUserCodeRequest{ClientID: codex.ClientID})
	if err != nil {
		return nil, fmt.Errorf("failed to encode codex device request: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, codexDeviceUserCodeURL, bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("failed to create codex device request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("failed to request codex device code: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	respBody, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, fmt.Errorf("failed to read codex device code response: %w", err)
	}

	if !codexDeviceIsSuccessStatus(resp.StatusCode) {
		if resp.StatusCode == http.StatusNotFound {
			return nil, fmt.Errorf("codex device endpoint is unavailable (status %d)", resp.StatusCode)
		}
		return nil, fmt.Errorf("codex device code request failed with status %d", resp.StatusCode)
	}

	var parsed codexDeviceUserCodeResponse
	if err := json.Unmarshal(respBody, &parsed); err != nil {
		return nil, fmt.Errorf("failed to decode codex device code response: %w", err)
	}

	return &parsed, nil
}

// ErrCodexDeviceExpired means that nobody entered the code in time.
var ErrCodexDeviceExpired = errors.New("codex device authentication timed out after 15 minutes")

func pollCodexDeviceToken(ctx context.Context, client *http.Client, login *CodexDeviceLogin) (*codexDeviceTokenResponse, error) {
	body, err := json.Marshal(codexDeviceTokenRequest{DeviceAuthID: login.deviceAuthID, UserCode: login.UserCode})
	if err != nil {
		return nil, fmt.Errorf("failed to encode codex device poll request: %w", err)
	}
	for time.Now().Before(login.Expires) {
		answer, waiting, errPoll := askCodexDeviceToken(ctx, client, body)
		if !waiting {
			return answer, errPoll
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(login.interval):
		}
	}
	return nil, ErrCodexDeviceExpired
}

// askCodexDeviceToken reports waiting while the code was not entered yet. A connection that
// or server that fails once in 15 minutes must not end the sign-in, so that counts as waiting too.
func askCodexDeviceToken(ctx context.Context, client *http.Client, body []byte) (answer *codexDeviceTokenResponse, waiting bool, err error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, codexDeviceTokenURL, bytes.NewReader(body))
	if err != nil {
		return nil, false, fmt.Errorf("failed to create codex device poll request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return nil, true, nil
	}
	defer func() { _ = resp.Body.Close() }()
	switch {
	case codexDeviceIsSuccessStatus(resp.StatusCode):
		var parsed codexDeviceTokenResponse
		if err = json.NewDecoder(resp.Body).Decode(&parsed); err != nil {
			return nil, false, fmt.Errorf("failed to decode codex device token response: %w", err)
		}
		return &parsed, false, nil
	case resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusNotFound,
		resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= http.StatusInternalServerError:
		return nil, true, nil
	}
	return nil, false, fmt.Errorf("codex device token polling failed with status %d", resp.StatusCode)
}

func parseCodexDevicePollInterval(raw json.RawMessage) time.Duration {
	defaultInterval := time.Duration(codexDeviceDefaultPollIntervalSeconds) * time.Second
	if len(raw) == 0 {
		return defaultInterval
	}

	var asString string
	if err := json.Unmarshal(raw, &asString); err == nil {
		if seconds, convErr := strconv.Atoi(strings.TrimSpace(asString)); convErr == nil && seconds > 0 {
			return time.Duration(seconds) * time.Second
		}
	}

	var asInt int
	if err := json.Unmarshal(raw, &asInt); err == nil && asInt > 0 {
		return time.Duration(asInt) * time.Second
	}

	return defaultInterval
}

func codexDeviceIsSuccessStatus(code int) bool {
	return code >= 200 && code < 300
}

func (a *CodexAuthenticator) buildAuthRecord(authSvc *codex.CodexAuth, authBundle *codex.CodexAuthBundle) (*coreauth.Auth, error) {
	tokenStorage := authSvc.CreateTokenStorage(authBundle)

	if tokenStorage == nil || tokenStorage.Email == "" {
		return nil, fmt.Errorf("codex token storage missing account information")
	}

	planType := ""
	hashAccountID := ""
	if tokenStorage.IDToken != "" {
		if claims, errParse := codex.ParseJWTToken(tokenStorage.IDToken); errParse == nil && claims != nil {
			planType = strings.TrimSpace(claims.CodexAuthInfo.ChatgptPlanType)
			accountID := strings.TrimSpace(claims.CodexAuthInfo.ChatgptAccountID)
			if accountID != "" {
				digest := sha256.Sum256([]byte(accountID))
				hashAccountID = hex.EncodeToString(digest[:])[:8]
			}
		}
	}

	fileName := codex.CredentialFileName(tokenStorage.Email, planType, hashAccountID, true)
	metadata := map[string]any{
		"email": tokenStorage.Email,
	}

	return &coreauth.Auth{
		ID:       fileName,
		Provider: a.Provider(),
		FileName: fileName,
		Storage:  tokenStorage,
		Metadata: metadata,
		Attributes: map[string]string{
			"plan_type": planType,
		},
	}, nil
}
