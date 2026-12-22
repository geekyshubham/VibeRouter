package auth

import (
	"context"
	"fmt"
	"net/http"
	"testing"
	"time"
)

func TestCallbackServerIgnoresOtherStates(t *testing.T) {
	srv, port, results, err := startCallbackServer(0, "/callback", "expected")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = srv.Shutdown(context.Background()) }()
	get := func(query string) int {
		resp, errGet := http.Get(fmt.Sprintf("http://127.0.0.1:%d/callback?%s", port, query))
		if errGet != nil {
			t.Fatal(errGet)
		}
		_ = resp.Body.Close()
		return resp.StatusCode
	}
	for _, query := range []string{"code=x&state=other", "code=x", "error=denied&state=other"} {
		if code := get(query); code != http.StatusBadRequest {
			t.Errorf("%s: %d, want 400", query, code)
		}
	}
	select {
	case result := <-results:
		t.Fatalf("a foreign callback ended the sign-in: %+v", result)
	default:
	}
	get("code=good&state=expected")
	get("code=again&state=expected")
	select {
	case result := <-results:
		if result.Code != "good" {
			t.Fatalf("result = %+v", result)
		}
	case <-time.After(time.Second):
		t.Fatal("the real callback was not delivered")
	}
}
