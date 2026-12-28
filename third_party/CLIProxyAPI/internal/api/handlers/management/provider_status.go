package management

import (
	"net/http"
	"strings"
	"time"

	"github.com/gin-gonic/gin"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/providerstatus"
)

// GetProviderStatus says whether the providers of the saved accounts report problems.
//
// GET /v0/management/provider-status
func (h *Handler) GetProviderStatus(c *gin.Context) {
	h.accounts.statusOnce.Do(func() {
		h.accounts.status = providerstatus.New(providerstatus.Options{
			Providers: h.accountProviders,
			Transport: func() http.RoundTripper { return h.accountTransport(nil) },
			Interval:  func() time.Duration { return time.Duration(h.consoleChoices().StatusRefreshMinutes) * time.Minute },
		})
	})
	c.JSON(http.StatusOK, h.accounts.status.Report())
}

func (h *Handler) accountProviders() []string {
	manager, _ := h.state()
	if manager == nil {
		return nil
	}
	var out []string
	for _, auth := range manager.List() {
		if listed(auth) {
			out = append(out, strings.ToLower(strings.TrimSpace(auth.Provider)))
		}
	}
	return out
}
