package management

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/gin-gonic/gin"
)

func TestAuthModeAlwaysRequiresAKey(t *testing.T) {
	gin.SetMode(gin.TestMode)
	rec := httptest.NewRecorder()
	c, _ := gin.CreateTestContext(rec)
	c.Request = httptest.NewRequest(http.MethodGet, "/v0/management/auth-mode", nil)
	c.Request.RemoteAddr = "127.0.0.1:54321"
	h := &Handler{}
	h.GetAuthMode(c)
	if rec.Code != http.StatusOK || rec.Body.String() != `{"authRequired":true,"app":"`+h.desktopApp()+`"}` {
		t.Fatalf("got %d %s", rec.Code, rec.Body.String())
	}
}
