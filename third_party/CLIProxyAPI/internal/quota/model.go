// Package quota reads how much each account has left, when that resets and how long it lasts.
// Checks only read. Starting a 5-hour limit is in start.go and using a saved reset in resets.go.
//
// The provider rules are a port of the Mac app's NativeUsageFetcher.swift, UsagePoller.swift,
// UsageForecast.swift and QuotaPoolMath.swift. Keep them alike.
package quota

import (
	"fmt"
	"slices"
	"strings"
	"time"
)

// Units a window is measured in.
const (
	unitPercent = "percent"
	unitCredits = "credits"
	unitUSD     = "usd"
)

const extraUsageLabel = "Extra usage"

// Lengths of the usual limits, in minutes.
const (
	fiveHours = 5 * 60
	oneDay    = 24 * 60
	oneWeek   = 7 * oneDay
	oneMonth  = 30 * oneDay
)

// Window is one limit of an account.
type Window struct {
	ID          string    `json:"id"`
	Label       string    `json:"label"`
	Unit        string    `json:"unit,omitempty"` // empty means percent
	UsedPercent float64   `json:"used_percent"`
	Used        float64   `json:"used,omitempty"`  // in Unit, only when Total is set
	Total       float64   `json:"total,omitempty"` // zero when the provider gives no amounts
	Minutes     int       `json:"minutes,omitempty"`
	ResetsAt    time.Time `json:"resets_at,omitzero"`
	Note        string    `json:"note,omitempty"`

	// The provider sent this limit without a value we understand. It is never shown as 0% or
	// 100%; finish drops it and names it instead.
	unreadable bool
}

func (w Window) hasReset(now time.Time) bool { return !w.ResetsAt.IsZero() && !w.ResetsAt.After(now) }

// used is the percent used at now. A limit whose reset has passed is empty again.
func (w Window) used(now time.Time) float64 {
	if w.hasReset(now) {
		return 0
	}
	return clamp(w.UsedPercent)
}

// isArgon marks Gemini 4 Argon's own weekly pool. Using it up leaves Gemini and Claude usable.
func (w Window) isArgon() bool { return strings.Contains(strings.ToLower(w.Label), "argon") }

func (w Window) isGoogle() bool {
	name := strings.ToLower(w.Label)
	return !w.isArgon() && (strings.Contains(name, "gemini") || strings.Contains(name, "google"))
}

// optional limits do not stop the account when they run out.
func (w Window) optional() bool { return w.isArgon() || w.Label == extraUsageLabel }

// Group is a set of limits that belong together, such as one of Antigravity's model pools.
type Group struct {
	ID       string   `json:"id"`
	Title    string   `json:"title"`
	Subtitle string   `json:"subtitle,omitempty"`
	Windows  []Window `json:"windows"`
}

// Plan is what the account pays for.
type Plan struct {
	Type  string `json:"type"`
	Label string `json:"label"`
}

// Resets counts the saved limit resets of an account.
type Resets struct {
	Available int `json:"available"`
	// Claude saves some resets until a limit is reached.
	UsableNow     bool      `json:"usable_now,omitempty"`
	NextExpiresAt time.Time `json:"next_expires_at,omitzero"`
	UseURL        string    `json:"use_url,omitempty"`
}

// Snapshot is the result of one check. It holds no credentials, because it is saved to disk.
type Snapshot struct {
	Windows []Window  `json:"windows,omitempty"`
	Groups  []Group   `json:"groups,omitempty"`
	Plan    Plan      `json:"plan"`
	Resets  *Resets   `json:"resets,omitempty"`
	Message string    `json:"message,omitempty"`
	At      time.Time `json:"at"`
}

type place struct {
	group  string
	window Window
}

func (s Snapshot) places() []place {
	var all []place
	for _, w := range s.Windows {
		all = append(all, place{window: w})
	}
	for _, g := range s.Groups {
		for _, w := range g.Windows {
			all = append(all, place{group: g.ID, window: w})
		}
	}
	return all
}

func (s Snapshot) hasLimits() bool { return len(s.places()) > 0 }

// finish drops the limits that could not be read, names them, and gives every limit an id.
func (s Snapshot) finish() Snapshot {
	var missing []string
	clean := func(windows []Window) []Window {
		kept, ids := []Window{}, map[string]int{}
		for _, w := range windows {
			if w.unreadable {
				if !slices.Contains(missing, w.Label) {
					missing = append(missing, w.Label)
				}
				continue
			}
			if w.ID == "" {
				w.ID = slug(w.Label)
			}
			if ids[w.ID]++; ids[w.ID] > 1 {
				w.ID = fmt.Sprintf("%s_%d", w.ID, ids[w.ID])
			}
			kept = append(kept, w)
		}
		return kept
	}
	s.Windows = clean(s.Windows)
	groups := make([]Group, 0, len(s.Groups))
	for _, g := range s.Groups {
		g.Windows = clean(g.Windows)
		groups = append(groups, g)
	}
	s.Groups = groups
	if len(missing) > 0 && s.Message == "" {
		s.Message = "Could not read: " + strings.Join(missing, ", ") + ". If this stays, update VibeRouter."
	}
	return s
}

// independentPools reports whether a provider's model families have separate limits, so one
// that is used up must not read as "nothing left".
func independentPools(provider string) bool {
	return provider == "antigravity" || provider == "gemini-cli" || provider == "gemini"
}

// headline picks the limit that stands for the account. With one pool it is the fullest limit.
// For Google's separate pools it is Google's own weekly limit, so a used-up Claude pool does not
// hide that Gemini still works; without one, the pool that has most left.
func (s Snapshot) headline(provider string, now time.Time) (place, bool) {
	all := s.places()
	fullest := func(from []place) (place, bool) {
		if len(from) == 0 {
			return place{}, false
		}
		return slices.MaxFunc(from, func(a, b place) int {
			if ua, ub := a.window.used(now), b.window.used(now); ua != ub {
				return compare(ua, ub)
			}
			return a.window.ResetsAt.Compare(b.window.ResetsAt) // the one that stays full longest
		}), true
	}
	if !independentPools(provider) {
		return fullest(filter(all, func(p place) bool { return p.window.Label != extraUsageLabel }))
	}
	weekly := filter(all, func(p place) bool {
		return p.window.isGoogle() && (p.window.Minutes == oneWeek || strings.Contains(strings.ToLower(p.window.Label), "weekly"))
	})
	if best, ok := fullest(weekly); ok {
		return best, true
	}
	peaks := all
	if len(s.Groups) > 0 {
		peaks = nil
		for _, g := range s.Groups {
			if peak, ok := fullest(filter(all, func(p place) bool { return p.group == g.ID })); ok {
				peaks = append(peaks, peak)
			}
		}
	}
	if len(peaks) == 0 {
		return place{}, false
	}
	return slices.MinFunc(peaks, func(a, b place) int { return compare(a.window.used(now), b.window.used(now)) }), true
}

func filter[T any](from []T, keep func(T) bool) []T {
	var out []T
	for _, item := range from {
		if keep(item) {
			out = append(out, item)
		}
	}
	return out
}

func compare(a, b float64) int {
	switch {
	case a < b:
		return -1
	case a > b:
		return 1
	}
	return 0
}
