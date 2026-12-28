package management

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/buildinfo"
)

const (
	// clientPortEnv is set by the Mac app when the user moved the port that tools connect to.
	clientPortEnv = "VIBEROUTER_CLIENT_PORT"

	// On a Mac the app answers clients on 8317 and passes requests on to this server on 8318.
	macClientPort  = 8317
	macBackendPort = 8318

	// InstanceHeader carries InstanceID on /healthz, so this server can tell whether another
	// port leads back to it or to some other program.
	InstanceHeader = "X-VibeRouter-Instance"
)

var startedAt = time.Now()

// The desktop app that runs this server, for texts that point to it.
const (
	appMac     = "mac"
	appWindows = "windows"
	appNone    = "none"
)

func desktopApp(goos string, ownPort int) string {
	switch {
	case goos == "windows":
		return appWindows
	case goos == "darwin" && (os.Getenv(clientPortEnv) != "" || ownPort == macBackendPort):
		return appMac
	}
	return appNone
}

func (h *Handler) desktopApp() string {
	if h == nil || h.cfg == nil {
		return desktopApp(runtime.GOOS, 0)
	}
	return desktopApp(runtime.GOOS, h.cfg.Port)
}

// publicBaseURL is the address that other computers reach this server at, or "".
func (h *Handler) publicBaseURL() string {
	if h.cfg == nil || strings.TrimSpace(h.cfg.PublicHost) == "" {
		return ""
	}
	return "https://" + strings.TrimSpace(h.cfg.PublicHost)
}

// InstanceID identifies this run of the server.
var InstanceID = newInstanceID()

func newInstanceID() string {
	raw := make([]byte, 16)
	_, _ = rand.Read(raw)
	return hex.EncodeToString(raw)
}

// clientPort returns the port that tools should be pointed at.
func clientPort(goos string, ownPort int) int {
	if port, err := strconv.Atoi(os.Getenv(clientPortEnv)); err == nil && port > 0 && port < 65536 {
		return port
	}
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

// ClientPort returns the port that tools, and the console's Playground, send requests to.
func (h *Handler) ClientPort() int {
	if h == nil || h.cfg == nil {
		return 0
	}
	return clientPort(runtime.GOOS, h.cfg.Port)
}

// GetClientInfo tells the console which address to show for connecting tools.
//
// GET /v0/management/client-info
func (h *Handler) GetClientInfo(c *gin.Context) {
	port := h.ClientPort()
	hostname, _ := os.Hostname()
	c.JSON(http.StatusOK, gin.H{
		"public_base_url": h.publicBaseURL(),
		"hostname":        strings.TrimSuffix(hostname, ".local"),
		"started_at":      wholeSeconds(startedAt),
		"app":             h.desktopApp(),
		"client_base_url": fmt.Sprintf("http://localhost:%d", port),
		"client_port_ok":  h.cfg == nil || port == h.cfg.Port || portLeadsHere(c.Request.Context(), port),
		"version":         buildinfo.Version,
		"platform":        runtime.GOOS,
	})
}
