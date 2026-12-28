package management

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"

	kiroauth "github.com/router-for-me/CLIProxyAPI/v7/internal/auth/kiro"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/misc"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/quota"
	sdkAuth "github.com/router-for-me/CLIProxyAPI/v7/sdk/auth"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

const signInCodeExpiredMessage = "The code has expired. Get a new one."

// deviceSignIn is a sign-in that waits for a code to be entered in a browser on any computer.
type deviceSignIn struct {
	url, code string
	expires   time.Time
	wait      func(context.Context) (*coreauth.Auth, error)
}

type deviceSignInRequest struct {
	Provider string `json:"provider"`
	Method   string `json:"method"`
	StartURL string `json:"start_url"`
	Region   string `json:"region"`
}

// requestError is a mistake in the request that its sender can correct.
type requestError string

func (e requestError) Error() string { return string(e) }

// PostDeviceSignIn starts a sign-in with a code. Its progress is read from /get-auth-status.
// The answer holds the code for the person and never the one this server asks with.
//
// POST /v0/management/device-sign-in {"provider": "kiro", "method": "google"}
func (h *Handler) PostDeviceSignIn(c *gin.Context) {
	var body deviceSignInRequest
	if err := c.ShouldBindJSON(&body); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	start := map[string]func(context.Context, deviceSignInRequest) (*deviceSignIn, error){
		"codex": h.startCodexSignIn, "kiro": h.startKiroSignIn,
	}[strings.ToLower(strings.TrimSpace(body.Provider))]
	if start == nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": "This provider does not sign in with a code."})
		return
	}
	provider := strings.ToLower(strings.TrimSpace(body.Provider))
	login, err := start(c.Request.Context(), body)
	var mistake requestError
	if errors.As(err, &mistake) {
		c.JSON(http.StatusBadRequest, gin.H{"error": string(mistake)})
		return
	}
	state, errState := misc.GenerateRandomState()
	if err == nil {
		err = errState
	}
	if err != nil {
		log.Errorf("%s sign-in could not start: %s", provider, causeOf(err))
		c.JSON(http.StatusBadGateway, gin.H{"error": quota.Label(provider) + " could not start the sign-in. Try again."})
		return
	}

	ctx := beginSignIn(PopulateAuthContext(context.Background(), c), state, provider, login.expires)
	go func() {
		record, errWait := login.wait(ctx)
		switch {
		case errWait == nil:
			h.finishSignIn(ctx, state, provider, record)
		case ctx.Err() != nil: // cancelled
		case errors.Is(errWait, sdkAuth.ErrCodexDeviceExpired) || !time.Now().Before(login.expires):
			failSignIn(state, provider, signInCodeExpiredMessage, errors.New("the code expired"))
		default:
			failSignIn(state, provider, signInRefusedMessage, errors.New(causeOf(errWait)))
		}
	}()
	c.JSON(http.StatusOK, gin.H{
		"status": "ok", "state": state, "url": login.url, "user_code": login.code,
		"url_has_code": login.code != "" && strings.Contains(login.url, login.code), "expires_at": wholeSeconds(login.expires),
	})
}

func (h *Handler) startCodexSignIn(ctx context.Context, _ deviceSignInRequest) (*deviceSignIn, error) {
	_, cfg := h.state()
	codex := sdkAuth.NewCodexAuthenticator()
	login, err := codex.StartDevice(ctx, cfg)
	if err != nil {
		return nil, err
	}
	return &deviceSignIn{url: login.URL, code: login.UserCode, expires: login.Expires, wait: func(ctx context.Context) (*coreauth.Auth, error) {
		return codex.WaitDevice(ctx, cfg, login)
	}}, nil
}

func (h *Handler) startKiroSignIn(ctx context.Context, body deviceSignInRequest) (*deviceSignIn, error) {
	_, cfg := h.state()
	client := kiroauth.NewClient(cfg, "")
	var login *kiroauth.DeviceLogin
	var err error
	switch strings.ToLower(strings.TrimSpace(body.Method)) {
	case "google":
		login, err = client.StartSocial(ctx, "Google")
	case "github":
		login, err = client.StartSocial(ctx, "Github")
	case "aws":
		login, err = client.StartAWS(ctx, "", "")
	case "organization":
		// The same rules as in StartAWS, whose refusals look like any other failure from here.
		region, start := strings.TrimSpace(body.Region), strings.TrimSpace(body.StartURL)
		if _, errRegion := kiroauth.Region(map[string]any{"region": region}); errRegion != nil {
			return nil, requestError("Enter the AWS region of your Identity Center directory, for example us-east-1.")
		}
		if page, errURL := url.Parse(start); errURL != nil || page.Scheme != "https" || page.Host == "" || page.User != nil {
			return nil, requestError("Enter a valid https start URL.")
		}
		login, err = client.StartAWS(ctx, region, start)
	default:
		return nil, requestError("Choose Google, GitHub, AWS Builder ID or your organization.")
	}
	if err != nil {
		return nil, err
	}
	return &deviceSignIn{url: login.URL, code: login.UserCode, expires: login.Expires(), wait: func(ctx context.Context) (*coreauth.Auth, error) {
		record, errWait := client.Wait(ctx, login)
		if errWait != nil {
			return nil, errWait
		}
		ask, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		who, errWho := quota.ReadKiroIdentity(ask, client.HTTP.Transport, record)
		if errWho != nil {
			log.Warnf("Kiro did not say whose sign-in this is: %s", causeOf(errWho))
		}
		return h.kiroAccount(record, who), nil
	}}, nil
}

// kiroAccount names the file after the person, as the Mac app does, so that signing in again
// replaces the account instead of adding it a second time.
func (h *Handler) kiroAccount(record map[string]any, who quota.KiroIdentity) *coreauth.Auth {
	identity := kiroauth.Value(record, "client_id", "refresh_token")
	label := "Kiro " + kiroauth.Value(record, "provider")
	if who.Email != "" {
		record["email"], label = who.Email, who.Email
	}
	fileName := ""
	if who.UserID != "" {
		record["user_id"] = who.UserID
		identity = "user:" + who.UserID
		if manager, _ := h.state(); manager != nil {
			for _, saved := range manager.List() {
				if strings.EqualFold(saved.Provider, "kiro") && savedText(saved, "user_id", "userId") == who.UserID && listed(saved) {
					fileName = accountName(saved)
				}
			}
		}
	}
	if fileName == "" {
		fileName = fmt.Sprintf("kiro-account-%x.json", sha256.Sum256([]byte(identity)))
	}
	return &coreauth.Auth{ID: fileName, FileName: fileName, Provider: "kiro", Label: label, Metadata: record}
}

var statusPattern = regexp.MustCompile(`(?i)(?:status|http) (\d{3})`)

// causeOf describes an error for the log. Its own text can hold what the provider answered.
func causeOf(err error) string {
	var timeout net.Error
	switch {
	case err == nil:
		return "no error"
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &timeout) && timeout.Timeout():
		return "it took too long"
	case errors.As(err, new(*url.Error)), errors.As(err, new(*net.OpError)):
		return "no connection"
	}
	if match := statusPattern.FindStringSubmatch(err.Error()); match != nil {
		return "HTTP " + match[1]
	}
	return fmt.Sprintf("unexpected answer (%T)", err)
}
