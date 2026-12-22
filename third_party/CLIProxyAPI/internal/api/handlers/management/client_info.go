package management

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/http"
	"runtime"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/buildinfo"
)

const (
	// On a Mac the app answers clients on 8317 and passes requests on to this server on 8318.
	macClientPort  = 8317
	macBackendPort = 8318

	// InstanceHeader carries InstanceID on /healthz, so this server can tell whether another
	// port leads back to it or to some other program.
	InstanceHeader = "X-VibeRouter-Instance"
)

// InstanceID identifies this run of the server.
var InstanceID = newInstanceID()

func newInstanceID() string {
	raw := make([]byte, 16)
	_, _ = rand.Read(raw)
	return hex.EncodeToString(raw)
}

// clientPort returns the port that tools should be pointed at.
func clientPort(goos string, ownPort int) int {
	if goos == "darwin" && ownPort == macBackendPort {
		return macClientPort
	}
	return ownPort
}

// portLeadsHere reports whether a request to the local port reaches this server.
func portLeadsHere(ctx context.Context, port int) bool {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fmt.Sprintf("http://127.0.0.1:%d/healthz", port), nil)
	if err != nil {
		return false
	}
	// A plain transport: a system proxy must not be asked about this computer's own port.
	transport := &http.Transport{DisableKeepAlives: true}
	resp, err := (&http.Client{Transport: transport}).Do(req)
	if err != nil {
		return false
	}
	defer func() { _ = resp.Body.Close() }()
	return resp.Header.Get(InstanceHeader) == InstanceID
}

// GetClientInfo tells the console which address to show for connecting tools.
//
// GET /v0/management/client-info
func (h *Handler) GetClientInfo(c *gin.Context) {
	ownPort := 0
	if h.cfg != nil {
		ownPort = h.cfg.Port
	}
	port := clientPort(runtime.GOOS, ownPort)
	c.JSON(http.StatusOK, gin.H{
		"client_base_url": fmt.Sprintf("http://localhost:%d", port),
		"client_port_ok":  port == ownPort || portLeadsHere(c.Request.Context(), port),
		"version":         buildinfo.Version,
		"platform":        runtime.GOOS,
	})
}
