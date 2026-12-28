package management

import (
	"net/http"

	"github.com/gin-gonic/gin"
)

type authModeResponse struct {
	AuthRequired bool   `json:"authRequired"`
	App          string `json:"app"` // the desktop app to open the console from, see desktopApp
}

// GetAuthMode tells the console to ask for a key or a sign-in ticket, which is now always.
//
// GET /v0/management/auth-mode → {"authRequired": true, "app": "none"}
//
// It is registered outside the management auth middleware because a page asks before it has
// anything to sign in with. A console page still open from an older version asks too.
func (h *Handler) GetAuthMode(c *gin.Context) {
	c.JSON(http.StatusOK, authModeResponse{AuthRequired: true, App: h.desktopApp()})
}
