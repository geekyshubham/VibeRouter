// Package kiro signs in to Kiro and renews its sessions.
package kiro

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/util"
)

const (
	DefaultRegion   = "us-east-1"
	BuilderStartURL = "https://view.awsapps.com/start"
	socialClientID  = "kiro-cli"
	deviceGrant     = "urn:ietf:params:oauth:grant-type:device_code"
)

var (
	regionPattern = regexp.MustCompile(`^[a-z]{2}(-[a-z]+)+-\d+$`)
	scopes        = []string{
		"codewhisperer:completions", "codewhisperer:analysis", "codewhisperer:conversations",
		"codewhisperer:transformations", "codewhisperer:taskassist",
	}
)

// Error carries the status the auth manager uses to choose a cooldown.
type Error struct {
	Status  int
	Message string
}

func (e *Error) Error() string   { return e.Message }
func (e *Error) StatusCode() int { return e.Status }

type Client struct {
	HTTP       *http.Client
	OIDCBase   func(region string) string
	APIBase    func(region string) string
	SocialBase func(region string) string
}

func NewClient(cfg *config.Config, proxyURL string) *Client {
	var sdk config.SDKConfig
	if cfg != nil {
		sdk = cfg.SDKConfig
	}
	if strings.TrimSpace(proxyURL) != "" {
		sdk.ProxyURL = proxyURL
	}
	return &Client{
		HTTP:       util.SetProxy(&sdk, &http.Client{Timeout: 30 * time.Second}),
		OIDCBase:   func(region string) string { return "https://oidc." + region + ".amazonaws.com" },
		APIBase:    func(region string) string { return "https://codewhisperer." + region + ".amazonaws.com" },
		SocialBase: func(region string) string { return "https://prod." + region + ".auth.desktop.kiro.dev" },
	}
}

// Value returns the first non-empty string stored under keys.
func Value(record map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := record[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

// Region returns the account's region, refusing anything that could redirect its token.
func Region(record map[string]any) (string, error) {
	region := Value(record, "region")
	if region == "" {
		return DefaultRegion, nil
	}
	if !regionPattern.MatchString(region) {
		return "", &Error{Status: http.StatusUnauthorized, Message: "The Kiro account has an invalid AWS region. Sign in again."}
	}
	return region, nil
}

func isAWS(record map[string]any) bool {
	method := strings.ToLower(Value(record, "auth_method", "authMethod"))
	if method == "social" || method == "imported" {
		return false
	}
	return method == "idc" || Value(record, "client_id", "clientId") != "" && Value(record, "client_secret", "clientSecret") != ""
}

// Refresh returns the fields to store after renewing the session.
func (c *Client) Refresh(ctx context.Context, record map[string]any) (map[string]any, error) {
	region, err := Region(record)
	if err != nil {
		return nil, err
	}
	refresh := Value(record, "refresh_token", "refreshToken")
	if refresh == "" {
		return nil, &Error{Status: http.StatusUnauthorized, Message: "The Kiro account has no refresh token. Sign in again."}
	}
	aws := isAWS(record)
	target, body := c.SocialBase(region)+"/refreshToken", map[string]any{"refreshToken": refresh}
	if aws {
		target = c.OIDCBase(region) + "/token"
		body = map[string]any{
			"clientId": Value(record, "client_id", "clientId"), "clientSecret": Value(record, "client_secret", "clientSecret"),
			"grantType": "refresh_token", "refreshToken": refresh,
		}
	}
	answer, status, err := c.post(ctx, target, body, nil)
	if err != nil {
		return nil, fmt.Errorf("kiro: renewing the session failed: %w", err)
	}
	if status != http.StatusOK || Value(answer, "accessToken", "access_token") == "" {
		if status == http.StatusOK || status == http.StatusBadRequest || status == http.StatusForbidden {
			status = http.StatusUnauthorized
		}
		return nil, &Error{Status: status, Message: fmt.Sprintf("Kiro refused to renew the session (%s).", refusal(answer, status))}
	}
	fields := sessionFields(answer, refresh)
	if arn := Value(answer, "profileArn", "profile_arn"); arn != "" {
		fields["profile_arn"] = arn
	} else if aws && Value(record, "profile_arn", "profileArn") == "" {
		if arn = c.profileArn(ctx, Value(fields, "access_token"), region); arn != "" {
			fields["profile_arn"] = arn
		}
	}
	return fields, nil
}

func refusal(answer map[string]any, status int) string {
	if code := Value(answer, "error"); code != "" {
		return code
	}
	return fmt.Sprintf("HTTP %d", status)
}

// sessionFields writes both spellings, because account files made by the Mac app hold both.
func sessionFields(answer map[string]any, oldRefresh string) map[string]any {
	access, refresh := Value(answer, "accessToken", "access_token"), Value(answer, "refreshToken", "refresh_token")
	if refresh == "" {
		refresh = oldRefresh
	}
	seconds := number(answer, 3600, "expiresIn", "expires_in")
	now := time.Now().UTC()
	expires := now.Add(time.Duration(seconds) * time.Second).Format(time.RFC3339)
	return map[string]any{
		"access_token": access, "accessToken": access, "refresh_token": refresh, "refreshToken": refresh,
		"expires_in": seconds, "expires_at": expires, "expired": expires, "last_refresh": now.Format(time.RFC3339),
	}
}

func number(record map[string]any, fallback int, keys ...string) int {
	for _, key := range keys {
		if value, ok := record[key].(float64); ok && value > 0 {
			return int(value)
		}
	}
	return fallback
}

// profileArn finds the profile Identity Center logins must send. Builder ID logins have none.
func (c *Client) profileArn(ctx context.Context, token, region string) string {
	answer, status, err := c.post(ctx, c.APIBase(region)+"/", map[string]any{}, map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "application/x-amz-json-1.0",
		"X-Amz-Target":  "AmazonCodeWhispererService.ListAvailableProfiles",
	})
	if err != nil || status != http.StatusOK {
		return ""
	}
	first := ""
	profiles, _ := answer["profiles"].([]any)
	for _, item := range profiles {
		profile, _ := item.(map[string]any)
		arn := Value(profile, "arn")
		if strings.HasPrefix(arn, "arn:aws:codewhisperer:"+region+":") {
			return arn
		}
		if first == "" {
			first = arn
		}
	}
	return first
}

// DeviceLogin is a sign-in waiting for approval in a browser on any computer.
type DeviceLogin struct {
	URL      string
	UserCode string

	target   string
	body     map[string]any
	record   map[string]any
	interval time.Duration
	expires  time.Time
	region   string
}

// Expires returns when the code stops working.
func (l *DeviceLogin) Expires() time.Time { return l.expires }

func (c *Client) StartAWS(ctx context.Context, region, startURL string) (*DeviceLogin, error) {
	if region == "" {
		region = DefaultRegion
	}
	if startURL == "" {
		startURL = BuilderStartURL
	}
	if !regionPattern.MatchString(region) {
		return nil, errors.New("enter the AWS region of your Identity Center directory, for example us-east-1")
	}
	if parsed, err := url.Parse(startURL); err != nil || parsed.Scheme != "https" || parsed.Host == "" || parsed.User != nil {
		return nil, errors.New("enter a valid https start URL")
	}
	base := c.OIDCBase(region)
	registered, status, err := c.post(ctx, base+"/client/register", map[string]any{
		"clientName": "Kiro", "clientType": "public", "scopes": scopes,
		"grantTypes": []string{deviceGrant, "refresh_token"}, "issuerUrl": startURL,
	}, nil)
	if err != nil {
		return nil, err
	}
	clientID, secret := Value(registered, "clientId"), Value(registered, "clientSecret")
	if status != http.StatusOK || clientID == "" || secret == "" {
		return nil, fmt.Errorf("could not register the sign-in with AWS (%s)", refusal(registered, status))
	}
	authorized, status, err := c.post(ctx, base+"/device_authorization", map[string]any{
		"clientId": clientID, "clientSecret": secret, "startUrl": startURL,
	}, nil)
	if err != nil {
		return nil, err
	}
	code := Value(authorized, "deviceCode")
	if status != http.StatusOK || code == "" {
		return nil, fmt.Errorf("could not start the AWS sign-in (%s)", refusal(authorized, status))
	}
	record := map[string]any{
		"type": "kiro", "auth_method": "idc", "provider": "AWS", "region": region, "start_url": startURL,
		"client_id": clientID, "client_secret": secret, "scopes": scopes, "oauth_flow": "DeviceCode",
	}
	if until := number(registered, 0, "clientSecretExpiresAt"); until > 0 {
		record["client_secret_expires_at"] = time.Unix(int64(until), 0).UTC().Format(time.RFC3339)
	}
	return &DeviceLogin{
		URL: Value(authorized, "verificationUriComplete", "verificationUri"), UserCode: Value(authorized, "userCode"),
		target: base + "/token", region: region, record: record,
		body:     map[string]any{"clientId": clientID, "clientSecret": secret, "grantType": deviceGrant, "deviceCode": code},
		interval: time.Duration(number(authorized, 5, "interval")) * time.Second,
		expires:  time.Now().Add(time.Duration(number(authorized, 600, "expiresIn")) * time.Second),
	}, nil
}

// StartSocial signs in with Google or GitHub.
func (c *Client) StartSocial(ctx context.Context, provider string) (*DeviceLogin, error) {
	base := c.SocialBase(DefaultRegion)
	answer, status, err := c.post(ctx, base+"/oauth/device/authorization", map[string]any{"clientId": socialClientID, "loginProvider": provider}, nil)
	if err != nil {
		return nil, err
	}
	code, page := Value(answer, "deviceCode"), Value(answer, "verificationUriComplete")
	if parsed, errURL := url.Parse(page); status != http.StatusOK || code == "" || errURL != nil || parsed.Scheme != "https" || parsed.Host != "app.kiro.dev" {
		return nil, fmt.Errorf("could not start the Kiro sign-in (%s)", refusal(answer, status))
	}
	return &DeviceLogin{
		URL: page, UserCode: Value(answer, "userCode"), target: base + "/oauth/device/poll", region: DefaultRegion,
		record:   map[string]any{"type": "kiro", "auth_method": "social", "provider": provider, "region": DefaultRegion},
		body:     map[string]any{"clientId": socialClientID, "deviceCode": code},
		interval: time.Duration(number(answer, 5_000, "intervalInMilliseconds")) * time.Millisecond,
		expires:  time.Now().Add(time.Duration(number(answer, 300_000, "expiresInMilliseconds")) * time.Millisecond),
	}, nil
}

// Wait polls until the sign-in is approved and returns the account record to store.
func (c *Client) Wait(ctx context.Context, login *DeviceLogin) (map[string]any, error) {
	delay := login.interval
	for time.Now().Before(login.expires) {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(delay):
		}
		answer, status, err := c.post(ctx, login.target, login.body, nil)
		if err != nil {
			return nil, err
		}
		progress := strings.ToLower(Value(answer, "error", "status"))
		if progress == "authorization_pending" {
			continue
		}
		if progress == "slow_down" {
			delay += 5 * time.Second
			continue
		}
		if status != http.StatusOK || Value(answer, "error") != "" || Value(answer, "accessToken", "access_token") == "" {
			return nil, fmt.Errorf("the Kiro sign-in was denied or expired (%s)", refusal(answer, status))
		}
		record := login.record
		for key, value := range sessionFields(answer, "") {
			record[key] = value
		}
		arn := Value(answer, "profileArn", "profile_arn")
		if arn == "" && isAWS(record) {
			arn = c.profileArn(ctx, Value(record, "access_token"), login.region)
		}
		record["profile_arn"] = arn
		record["disabled"] = false
		return record, nil
	}
	return nil, errors.New("the Kiro sign-in timed out")
}

func (c *Client) post(ctx context.Context, target string, body map[string]any, headers map[string]string) (map[string]any, int, error) {
	data, err := json.Marshal(body)
	if err != nil {
		return nil, 0, err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(data))
	if err != nil {
		return nil, 0, err
	}
	request.Header.Set("Content-Type", "application/json")
	for key, value := range headers {
		request.Header.Set(key, value)
	}
	response, err := c.HTTP.Do(request)
	if err != nil {
		return nil, 0, err
	}
	defer func() { _ = response.Body.Close() }()
	raw, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if err != nil {
		return nil, 0, err
	}
	var answer map[string]any
	_ = json.Unmarshal(raw, &answer)
	return answer, response.StatusCode, nil
}
