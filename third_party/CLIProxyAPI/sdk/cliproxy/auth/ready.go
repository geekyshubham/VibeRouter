package auth

import (
	"net/http"
	"time"
)

// ReadyFor reports whether the account can be expected to serve the model now. It is
// stricter than request routing, which still tries an account whose sign-in failed.
func (a *Auth) ReadyFor(model string, now time.Time) bool {
	if blocked, _, _ := isAuthBlockedForModel(a, model, now); blocked {
		return false
	}
	if a.Unavailable && (a.NextRetryAfter.IsZero() || a.NextRetryAfter.After(now)) {
		return false
	}
	return a.Status != StatusError || a.LastError == nil || a.LastError.HTTPStatus != http.StatusUnauthorized
}
