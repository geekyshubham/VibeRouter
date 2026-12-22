package auth

import (
	"crypto/subtle"
	"errors"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	log "github.com/sirupsen/logrus"
)

type callbackResult struct {
	Code  string
	Error string
	State string
}

// startCallbackServer waits on this computer for the browser to come back from a sign-in
// page. Anything can open a local address, so requests without this sign-in's state are
// refused and the wait goes on.
func startCallbackServer(port int, path, state string) (*http.Server, int, <-chan callbackResult, error) {
	listener, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
	if err != nil {
		return nil, 0, nil, err
	}
	port = listener.Addr().(*net.TCPAddr).Port
	resultCh := make(chan callbackResult, 1)

	mux := http.NewServeMux()
	mux.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		q := r.URL.Query()
		result := callbackResult{
			Code:  strings.TrimSpace(q.Get("code")),
			Error: strings.TrimSpace(q.Get("error")),
			State: strings.TrimSpace(q.Get("state")),
		}
		if subtle.ConstantTimeCompare([]byte(result.State), []byte(state)) != 1 {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte("<h1>This sign-in link is out of date</h1><p>Start the sign-in again.</p>"))
			return
		}
		select {
		case resultCh <- result:
		default:
		}
		if result.Code != "" && result.Error == "" {
			_, _ = w.Write([]byte("<h1>Login successful</h1><p>You can close this window.</p>"))
			return
		}
		_, _ = w.Write([]byte("<h1>Login failed</h1><p>Start the sign-in again.</p>"))
	})

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
		WriteTimeout:      5 * time.Second,
	}
	go func() {
		if errServe := srv.Serve(listener); errServe != nil && !errors.Is(errServe, http.ErrServerClosed) {
			log.Warnf("sign-in callback server error: %v", errServe)
		}
	}()
	return srv, port, resultCh, nil
}
