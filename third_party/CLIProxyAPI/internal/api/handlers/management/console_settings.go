package management

import (
	"errors"
	"net/http"

	"github.com/gin-gonic/gin"
	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
)

type consoleSettingsBody struct {
	consoledata.Settings
	UsageBytes int64 `json:"usage_bytes"`
}

// GetConsoleSettings returns the settings the console keeps for itself, outside config.yaml.
func (h *Handler) GetConsoleSettings(c *gin.Context) {
	if _, settings := h.ConsoleData(); settings != nil {
		writeConsoleSettings(c, settings.Get())
		return
	}
	c.JSON(http.StatusServiceUnavailable, gin.H{"error": notReadyMessage})
}

// PatchConsoleSettings changes the settings that are named and returns all of them.
func (h *Handler) PatchConsoleSettings(c *gin.Context) {
	_, settings := h.ConsoleData()
	if settings == nil {
		c.JSON(http.StatusServiceUnavailable, gin.H{"error": notReadyMessage})
		return
	}
	var patch consoledata.Patch
	if err := c.ShouldBindJSON(&patch); err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": invalidBodyMessage})
		return
	}
	next, err := settings.Update(patch)
	if errors.Is(err, consoledata.ErrOutOfRange) {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	if err != nil {
		log.WithError(err).Error("failed to save the console settings")
		c.JSON(http.StatusInternalServerError, gin.H{"error": saveFailedMessage})
		return
	}
	if u := currentUsage.Load(); u != nil && patch.UsageKeepDays != nil {
		u.ledger.DropOld()
	}
	writeConsoleSettings(c, next)
}

func writeConsoleSettings(c *gin.Context, settings consoledata.Settings) {
	body := consoleSettingsBody{Settings: settings}
	if u := currentUsage.Load(); u != nil {
		body.UsageBytes = u.ledger.Bytes()
	}
	c.JSON(http.StatusOK, body)
}
