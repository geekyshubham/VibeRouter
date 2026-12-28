package management

import (
	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
)

// ConsoleData returns the console's data folder and its settings, opened on first use and
// shared by every console endpoint. Both are zero when no folder can be found.
func (h *Handler) ConsoleData() (dir string, settings *consoledata.Store) {
	h.consoleOnce.Do(func() {
		found, err := consoledata.Dir(h.configFilePath)
		if err != nil {
			log.WithError(err).Warn("the console cannot save usage, prices or settings")
			return
		}
		store, err := consoledata.OpenStore(found)
		if err != nil {
			log.WithError(err).Warn("using the default console settings")
		}
		h.consoleDir, h.consoleSettings = found, store
	})
	return h.consoleDir, h.consoleSettings
}
