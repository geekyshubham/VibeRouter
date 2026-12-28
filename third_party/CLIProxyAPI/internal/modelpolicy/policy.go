// Package modelpolicy holds which models the user turned off.
//
// The policy is a small immutable snapshot swapped atomically on startup,
// config hot-reload, and management-console mutations, so request paths can
// read it without locks.
package modelpolicy

import (
	"strings"
	"sync/atomic"
)

// Policy is the immutable snapshot of the routing settings.
type Policy struct {
	// DisabledModels are hidden from /v1/models and rejected when requested.
	DisabledModels []string
}

var current atomic.Pointer[Policy]

func init() {
	current.Store(&Policy{})
}

// Sync refreshes the active policy from the routing config values. Call after
// the config loads or hot-reloads, and after management-console mutations of
// the routing settings (followed by an invalidation of the registry's
// model-listing cache).
func Sync(disabledModels []string) {
	current.Store(&Policy{DisabledModels: append([]string(nil), disabledModels...)})
}

func normalize(id string) string {
	return strings.ToLower(strings.TrimSpace(id))
}

// IsDisabled reports whether the model is excluded from serving and listing.
func IsDisabled(modelID string) bool {
	id := normalize(modelID)
	if id == "" {
		return false
	}
	for _, disabled := range current.Load().DisabledModels {
		if normalize(disabled) == id {
			return true
		}
	}
	return false
}
