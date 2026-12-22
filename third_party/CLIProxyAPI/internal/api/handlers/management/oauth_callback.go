package management

import (
	"errors"
	"net/http"
	"net/url"
	"strings"

	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"
)

type oauthCallbackRequest struct {
	Provider    string `json:"provider"`
	RedirectURL string `json:"redirect_url"`
	Code        string `json:"code"`
	State       string `json:"state"`
	Error       string `json:"error"`
}

// PostOAuthCallback finishes a sign-in with the address the browser ended on, for a browser
// that runs on another computer.
func (h *Handler) PostOAuthCallback(c *gin.Context) {
	refuse := func(status int, message string) { c.JSON(status, gin.H{"error": message}) }

	var req oauthCallbackRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		refuse(http.StatusBadRequest, invalidBodyMessage)
		return
	}
	provider, err := NormalizeOAuthProvider(req.Provider)
	if err != nil {
		refuse(http.StatusBadRequest, "This provider does not use browser sign-in.")
		return
	}

	state := strings.TrimSpace(req.State)
	code := strings.TrimSpace(req.Code)
	errMsg := strings.TrimSpace(req.Error)
	if rawRedirect := strings.TrimSpace(req.RedirectURL); rawRedirect != "" {
		u, errParse := url.Parse(rawRedirect)
		if errParse != nil {
			refuse(http.StatusBadRequest, "Paste the full address of the page the browser ended on.")
			return
		}
		q := u.Query()
		if state == "" {
			state = strings.TrimSpace(q.Get("state"))
		}
		if code == "" {
			code = strings.TrimSpace(q.Get("code"))
		}
		if errMsg == "" {
			errMsg = strings.TrimSpace(q.Get("error"))
		}
	}
	if ValidateOAuthState(state) != nil || (code == "" && errMsg == "") {
		refuse(http.StatusBadRequest, "Paste the full address of the page the browser ended on.")
		return
	}

	session, ok := oauthSessions.Get(state)
	switch {
	case !ok:
		refuse(http.StatusNotFound, signInOtherBrowserMessage)
		return
	case session.Status != "":
		refuse(http.StatusConflict, session.Status)
		return
	case session.Done:
		refuse(http.StatusConflict, signInNotWaitingMessage)
		return
	case session.Provider != provider:
		refuse(http.StatusBadRequest, signInOtherBrowserMessage)
		return
	}

	if _, err = WriteOAuthCallbackFileForPendingSession(h.cfg.AuthDir, provider, state, code, errMsg); err != nil {
		if errors.Is(err, errOAuthSessionNotPending) {
			refuse(http.StatusConflict, signInNotWaitingMessage)
			return
		}
		log.WithError(err).Error("failed to store the OAuth callback")
		refuse(http.StatusInternalServerError, signInSaveFailedMessage)
		return
	}
	c.JSON(http.StatusOK, gin.H{"status": "ok"})
}
