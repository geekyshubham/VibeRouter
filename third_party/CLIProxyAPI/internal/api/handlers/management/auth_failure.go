package management

import (
	"time"

	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

// lastFailure is what the console needs to say why an account has an error, and whether that is
// over. The account keeps its error until the same model answers again, which can be never.
type lastFailure struct {
	Status        int        `json:"status"` // 0 when unknown
	At            time.Time  `json:"at"`
	RetryAt       *time.Time `json:"retry_at"` // null when no pause is set
	AnsweredSince bool       `json:"answered_since"`
}

// lastFailureOf returns nil for an account without an error.
func lastFailureOf(auth *coreauth.Auth) *lastFailure {
	if auth.Status != coreauth.StatusError && !auth.Unavailable {
		return nil
	}
	var newest *coreauth.ModelState
	var answered time.Time
	for _, state := range auth.ModelStates {
		switch {
		case state == nil:
		case state.LastError == nil && state.Status == coreauth.StatusActive:
			if state.UpdatedAt.After(answered) {
				answered = state.UpdatedAt
			}
		case state.Status == coreauth.StatusError && (newest == nil || state.UpdatedAt.After(newest.UpdatedAt)):
			newest = state
		}
	}
	failure, cause, retry := &lastFailure{At: auth.UpdatedAt}, auth.LastError, auth.NextRetryAfter
	if newest != nil {
		failure.At, cause, retry = newest.UpdatedAt, newest.LastError, newest.NextRetryAfter
	}
	if cause != nil {
		failure.Status = cause.HTTPStatus
	}
	failure.At = wholeSeconds(failure.At)
	if !retry.IsZero() {
		at := wholeSeconds(retry)
		failure.RetryAt = &at
	}
	failure.AnsweredSince = newest != nil && answered.After(newest.UpdatedAt)
	return failure
}
