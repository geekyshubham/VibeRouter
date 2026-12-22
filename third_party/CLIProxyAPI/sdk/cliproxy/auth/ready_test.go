package auth

import (
	"testing"
	"time"
)

func TestReadyFor(t *testing.T) {
	now := time.Now()
	later := now.Add(time.Hour)
	for name, tc := range map[string]struct {
		auth *Auth
		want bool
	}{
		"healthy":         {&Auth{Status: StatusActive}, true},
		"disabled":        {&Auth{Disabled: true}, false},
		"sign-in revoked": {&Auth{Status: StatusError, Unavailable: true}, false},
		"refused by the provider": {&Auth{Status: StatusError, LastError: &Error{HTTPStatus: 401}, ModelStates: map[string]*ModelState{
			"other": {Status: StatusError, Unavailable: true, NextRetryAfter: later},
		}}, false},
		"this model is out of quota": {&Auth{Status: StatusError, ModelStates: map[string]*ModelState{
			"m": {Status: StatusError, Unavailable: true, NextRetryAfter: later, Quota: QuotaState{Exceeded: true}},
		}}, false},
		"another model is out of quota": {&Auth{Status: StatusError, LastError: &Error{HTTPStatus: 429}, ModelStates: map[string]*ModelState{
			"other": {Status: StatusError, Unavailable: true, NextRetryAfter: later, Quota: QuotaState{Exceeded: true}},
		}}, true},
		"the wait is over": {&Auth{Status: StatusError, Unavailable: true, NextRetryAfter: now.Add(-time.Minute)}, true},
	} {
		if got := tc.auth.ReadyFor("m", now); got != tc.want {
			t.Errorf("%s: ready = %v, want %v", name, got, tc.want)
		}
	}
}
