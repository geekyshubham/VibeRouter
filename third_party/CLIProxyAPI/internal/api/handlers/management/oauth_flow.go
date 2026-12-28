package management

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	log "github.com/sirupsen/logrus"
)

const (
	signInWait         = 5 * time.Minute
	signInPollInterval = 500 * time.Millisecond

	signInStartFailedMessage  = "The sign-in could not be started. Try again."
	signInRefusedMessage      = "The provider did not accept the sign-in. Try again."
	signInTimedOutMessage     = "The sign-in took too long. Try again."
	signInNoAccountMessage    = "The account's details could not be read. Try again."
	signInNoProjectMessage    = "Google Cloud could not be set up for this account. Try again, or choose another project."
	signInCloudAPIOffMessage  = "The Gemini for Google Cloud API is off for this project. Turn it on in Google Cloud and try again."
	signInSaveFailedMessage   = "The account could not be saved. Check that this disk has free space and try again."
	signInNotWaitingMessage   = "This sign-in is no longer waiting. Start it again."
	signInOtherBrowserMessage = "That address belongs to another sign-in. Copy the one from the newest sign-in page."
)

// beginOAuthSession records a sign-in that is about to wait for the browser. The returned
// context ends when the user cancels it.
func beginOAuthSession(ctx context.Context, state, provider string) context.Context {
	return beginSignIn(ctx, state, provider, time.Now().Add(signInWait))
}

// beginSignIn is beginOAuthSession for a link or code that works until deadline.
func beginSignIn(ctx context.Context, state, provider string, deadline time.Time) context.Context {
	ctx, cancel := context.WithCancel(ctx)
	oauthSessions.register(state, provider, deadline, cancel)
	return ctx
}

// signInStartFailed answers a sign-in request that never got as far as the browser.
func signInStartFailed(c *gin.Context, provider string, err error) {
	log.WithError(err).Errorf("%s sign-in could not start", provider)
	c.JSON(http.StatusInternalServerError, gin.H{"error": signInStartFailedMessage})
}

// failSignIn ends a waiting sign-in with a message for the user. Details go to the log.
func failSignIn(state, provider, message string, err error) {
	if IsOAuthSessionPending(state, provider) {
		log.Errorf("%s sign-in failed: %v", provider, err)
	}
	SetOAuthSessionError(state, message)
}

// forwardCallback sends the browser from the port the provider redirects to on to this server.
func (h *Handler) forwardCallback(c *gin.Context, state, provider string, port int, path string) (*callbackForwarder, bool) {
	if !isWebUIRequest(c) {
		return nil, true
	}
	target, err := h.managementCallbackURL(path)
	if err != nil {
		oauthSessions.cancel(state)
		signInStartFailed(c, provider, err)
		return nil, false
	}
	forwarder, err := startCallbackForwarder(port, provider, target)
	if err != nil {
		oauthSessions.cancel(state)
		log.WithError(err).Errorf("%s sign-in could not listen for the browser", provider)
		c.JSON(http.StatusConflict, gin.H{"error": fmt.Sprintf("Another program is using port %d, which this sign-in needs. Close it and try again.", port)})
		return nil, false
	}
	return forwarder, true
}

// waitForCallback waits until the browser comes back from the provider and returns the code.
// It reports false when the sign-in failed or was cancelled.
func (h *Handler) waitForCallback(ctx context.Context, state, provider string) (string, bool) {
	path := filepath.Join(h.cfg.AuthDir, fmt.Sprintf(".oauth-%s-%s.oauth", provider, state))
	defer func() { _ = os.Remove(path) }()
	deadline := time.NewTimer(signInWait)
	defer deadline.Stop()
	poll := time.NewTicker(signInPollInterval)
	defer poll.Stop()
	for {
		if data, err := os.ReadFile(path); err == nil {
			var payload oauthCallbackFilePayload
			if err = json.Unmarshal(data, &payload); err == nil {
				switch {
				case payload.Error == "access_denied":
					failSignIn(state, provider, "The sign-in was cancelled in the browser. Try again.", errors.New(payload.Error))
				case payload.Error != "":
					failSignIn(state, provider, signInRefusedMessage, errors.New(payload.Error))
				case payload.Code == "":
					failSignIn(state, provider, signInRefusedMessage, errors.New("the callback had no code"))
				default:
					return strings.TrimSpace(payload.Code), true
				}
				return "", false
			}
		}
		select {
		case <-ctx.Done():
			return "", false
		case <-deadline.C:
			failSignIn(state, provider, signInTimedOutMessage, errors.New("no callback"))
			return "", false
		case <-poll.C:
			if !IsOAuthSessionPending(state, provider) {
				return "", false
			}
		}
	}
}

// finishSignIn saves the new account, unless the sign-in was cancelled in the meantime.
func (h *Handler) finishSignIn(ctx context.Context, state, provider string, record *coreauth.Auth) {
	if !IsOAuthSessionPending(state, provider) {
		return
	}
	path, err := h.saveTokenRecord(ctx, record)
	if err != nil {
		failSignIn(state, provider, signInSaveFailedMessage, err)
		return
	}
	log.Infof("%s sign-in saved to %s", provider, filepath.Base(path))
	account := &signedInAccount{Name: filepath.Base(path), Provider: record.Provider, Label: authEmail(record)}
	if account.Label == "" {
		account.Label = record.Label
	}
	oauthSessions.complete(state, account)
	CompleteOAuthSessionsByProvider(provider)
}

// DeleteOAuthSession cancels a sign-in that is waiting for the browser.
//
// DELETE /v0/management/oauth-session?state=...
func (h *Handler) DeleteOAuthSession(c *gin.Context) {
	if !oauthSessions.cancel(c.Query("state")) {
		c.JSON(http.StatusNotFound, gin.H{"error": signInNotWaitingMessage})
		return
	}
	c.JSON(http.StatusOK, gin.H{"status": "ok"})
}

// GetAuthStatus reports how far a sign-in has come: "wait", "ok", "error" or "unknown".
//
// GET /v0/management/get-auth-status?state=...
func (h *Handler) GetAuthStatus(c *gin.Context) {
	session, ok := oauthSessions.Get(c.Query("state"))
	switch {
	case !ok:
		c.JSON(http.StatusOK, gin.H{"status": "unknown"})
	case session.Done && session.Account != nil:
		c.JSON(http.StatusOK, gin.H{"status": "ok", "account": session.Account})
	case session.Done:
		c.JSON(http.StatusOK, gin.H{"status": "ok"})
	case session.Status != "":
		c.JSON(http.StatusOK, gin.H{"status": "error", "error": session.Status})
	case session.Deadline.IsZero():
		c.JSON(http.StatusOK, gin.H{"status": "wait"})
	default:
		c.JSON(http.StatusOK, gin.H{"status": "wait", "expires_at": wholeSeconds(session.Deadline)})
	}
}

func wholeSeconds(at time.Time) time.Time { return at.UTC().Truncate(time.Second) }
