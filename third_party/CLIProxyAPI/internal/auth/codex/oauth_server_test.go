package codex

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"testing"
	"time"
)

func TestOAuthServerListensLocallyAndIgnoresOtherStates(t *testing.T) {
	free, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := free.Addr().(*net.TCPAddr).Port
	_ = free.Close()

	s := NewOAuthServer(port, "expected")
	if err = s.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = s.Stop(context.Background()) }()

	for _, query := range []string{"code=x&state=other", "code=x", "error=access_denied"} {
		resp, errGet := http.Get(fmt.Sprintf("http://127.0.0.1:%d/auth/callback?%s", port, query))
		if errGet != nil {
			t.Fatal(errGet)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Errorf("%s: %d, want 400", query, resp.StatusCode)
		}
	}
	if result, errWait := s.WaitForCallback(50 * time.Millisecond); errWait == nil {
		t.Fatalf("a foreign callback ended the sign-in: %+v", result)
	}
	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/auth/callback?code=good&state=expected", port))
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if result, errWait := s.WaitForCallback(time.Second); errWait != nil || result.Code != "good" {
		t.Fatalf("result = %+v, %v", result, errWait)
	}
}
