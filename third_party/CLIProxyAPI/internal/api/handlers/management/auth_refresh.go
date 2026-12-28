package management

import (
	"context"
	"errors"
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"

	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

const cannotRenewMessage = "This sign-in cannot be renewed. Sign in again."

// PostAuthFileRefresh renews one account's sign-in now.
//
// POST /v0/management/auth-files/refresh {"name": "claude-one.json"}
func (h *Handler) PostAuthFileRefresh(c *gin.Context) {
	manager, _ := h.state()
	if manager == nil {
		c.JSON(http.StatusServiceUnavailable, gin.H{"error": notReadyMessage})
		return
	}
	var body struct {
		Name string `json:"name"`
	}
	if err := c.ShouldBindJSON(&body); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	name := strings.TrimSpace(body.Name)
	if name == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": accountMissingMessage})
		return
	}
	auth := h.findAuthForDelete(name)
	if auth == nil {
		c.JSON(http.StatusNotFound, gin.H{"error": accountNotFoundMessage})
		return
	}
	// Closing the page must not interrupt a renewal: the old token no longer works once it was sent.
	err := manager.RefreshNow(context.WithoutCancel(c.Request.Context()), auth.ID)
	if errors.Is(err, coreauth.ErrCannotRenew) || signInRefused(err) {
		c.JSON(http.StatusConflict, gin.H{"error": cannotRenewMessage})
		return
	}
	if err != nil {
		log.Warnf("a %s sign-in could not be renewed: %s", auth.Provider, causeOf(err))
		c.JSON(http.StatusBadGateway, gin.H{"error": providerUnreachableMessage})
		return
	}
	answer := gin.H{"status": "ok"}
	if renewed, ok := manager.GetByID(auth.ID); ok && !renewed.LastRefreshedAt.IsZero() {
		answer["renewed_at"] = wholeSeconds(renewed.LastRefreshedAt)
	}
	c.JSON(http.StatusOK, answer)
}
