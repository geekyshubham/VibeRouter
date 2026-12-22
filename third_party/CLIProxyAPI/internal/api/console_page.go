package api

import (
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"regexp"
	"strings"

	"github.com/gin-gonic/gin"
)

var inlineScript = regexp.MustCompile(`(?s)<script\b[^>]*>(.*?)</script>`)

// setConsolePageHeaders stops other pages from framing the console and stops anything that is
// not part of the page itself from running in it. The page can change every account and key.
func setConsolePageHeaders(c *gin.Context, page []byte, clientPort int) {
	scripts := make([]string, 0, 2)
	for _, match := range inlineScript.FindAllSubmatch(page, -1) {
		sum := sha256.Sum256(match[1])
		scripts = append(scripts, "'sha256-"+base64.StdEncoding.EncodeToString(sum[:])+"'")
	}
	if len(scripts) == 0 {
		scripts = append(scripts, "'none'")
	}
	// The Playground sends its requests to the port that tools use, which is another origin.
	connect := "connect-src 'self'"
	if clientPort > 0 {
		connect += fmt.Sprintf(" http://localhost:%d http://127.0.0.1:%d", clientPort, clientPort)
	}
	c.Header("Content-Security-Policy", strings.Join([]string{
		"default-src 'none'",
		"script-src " + strings.Join(scripts, " "),
		"style-src 'unsafe-inline'", // the page is one file, and its styles include attributes
		"img-src 'self' data:",
		"font-src data:",
		connect,
		"form-action 'self'",
		"base-uri 'none'",
		"frame-ancestors 'none'",
	}, "; "))
	c.Header("X-Content-Type-Options", "nosniff")
	c.Header("Referrer-Policy", "no-referrer")
}
