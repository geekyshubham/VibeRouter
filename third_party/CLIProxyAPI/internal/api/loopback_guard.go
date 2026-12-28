package api

import (
	"net"
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
)

// loopbackGuard refuses browser-driven requests that reach a loopback listener from
// somewhere else on the web.
//
// A page can make the visitor's browser call 127.0.0.1, and DNS rebinding can make a
// hostile site resolve to it and so look same-origin. In both cases the browser names the
// site in Host or Origin, so a request arriving over loopback must name loopback in both.
// Requests from other machines are not affected; they are judged by the usual auth rules.
// publicHost is one more accepted name, for a local HTTPS proxy such as "tailscale serve".
func loopbackGuard(publicHost string) gin.HandlerFunc {
	publicHost, _ = hostnameOnly(publicHost)
	isPublic := func(host string) bool { return publicHost != "" && host == publicHost }
	return func(c *gin.Context) {
		peer, _, err := net.SplitHostPort(c.Request.RemoteAddr)
		if err != nil || !hostIsLoopback(peer) {
			c.Next()
			return
		}
		if host, ok := hostnameOnly(c.Request.Host); ok && !hostIsLoopback(host) && !isPublic(host) {
			c.AbortWithStatusJSON(http.StatusForbidden, gin.H{"error": "VibeRouter only answers requests addressed to localhost."})
			return
		}
		if origin := strings.TrimSpace(c.Request.Header.Get("Origin")); origin != "" && !localOriginAllowed(origin) && !isPublicOrigin(origin, publicHost) {
			c.AbortWithStatusJSON(http.StatusForbidden, gin.H{"error": "VibeRouter does not accept requests from web pages."})
			return
		}
		c.Next()
	}
}

func isPublicOrigin(origin, publicHost string) bool {
	return publicHost != "" && strings.EqualFold(origin, "https://"+publicHost)
}

// localOriginAllowed accepts loopback pages and desktop apps whose windows use their own
// scheme, such as vscode-webview://. "null" and every other website are refused.
func localOriginAllowed(origin string) bool {
	host, ok := originHost(origin)
	if !ok {
		return false
	}
	scheme, _, _ := strings.Cut(strings.ToLower(origin), "://")
	return (scheme != "http" && scheme != "https") || hostIsLoopback(host)
}
