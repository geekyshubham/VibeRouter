package quota

import (
	"slices"
	"time"
)

// reading is one value of one limit. Only percentages and reset times are kept.
type reading struct {
	At       time.Time `json:"at"`
	Used     float64   `json:"used"`
	ResetsAt time.Time `json:"resets_at,omitzero"`
}

// pace holds the readings of the last day, by account and then by limit. Two groups of one
// account can have limits of the same name, so the group is part of the limit's key.
type pace map[string]map[string][]reading

func (p place) key() string { return p.group + "|" + p.window.ID }

// paceLookback is how far back use is measured. An hour says how fast a 5-hour limit goes. A
// weekly one needs a whole day, nights included.
func paceLookback(w Window) time.Duration {
	if w.Minutes > 0 && w.Minutes <= 6*60 {
		return time.Hour
	}
	return 24 * time.Hour
}

func (p pace) record(account string, s Snapshot) {
	limits := p[account]
	if limits == nil {
		limits = map[string][]reading{}
		p[account] = limits
	}
	for _, at := range s.places() {
		if at.window.optional() {
			continue
		}
		all := limits[at.key()]
		next := reading{At: s.At, Used: at.window.UsedPercent, ResetsAt: at.window.ResetsAt}
		if n := len(all); n > 0 && !next.At.After(all[n-1].At) {
			continue
		} else if n > 1 && next.At.Sub(all[n-2].At) < paceLookback(at.window)/12 && next.Used >= all[n-1].Used {
			// The last reading is always the newest one. The ones before it stay apart.
			all = all[:n-1]
		}
		limits[at.key()] = append(all, next)
	}
	for key, all := range limits {
		all = slices.DeleteFunc(all, func(r reading) bool { return s.At.Sub(r.At) > 24*time.Hour })
		if limits[key] = all; len(all) == 0 {
			delete(limits, key)
		}
	}
}

// runsOutAt says when a limit is used up at the current pace. It is zero without enough recent
// readings, when the limit is used up already or not in use, and when it resets first.
func (p pace) runsOutAt(account string, at place, now time.Time) time.Time {
	w := at.window
	if w.hasReset(now) || w.UsedPercent >= 100 {
		return time.Time{}
	}
	all := p[account][at.key()]
	perSecond := percentPerSecond(all, paceLookback(w), now)
	if perSecond <= 0 {
		return time.Time{}
	}
	out := all[len(all)-1].At.Add(time.Duration((100 - w.UsedPercent) / perSecond * float64(time.Second)))
	if out.Before(now) {
		out = now
	}
	if !w.ResetsAt.IsZero() && !out.Before(w.ResetsAt) {
		return time.Time{}
	}
	return out
}

func percentPerSecond(all []reading, lookback time.Duration, now time.Time) float64 {
	recent := filter(all, func(r reading) bool { return !r.At.Before(now.Add(-lookback)) && !r.At.After(now) })
	if len(recent) < 2 {
		return 0
	}
	span := recent[len(recent)-1].At.Sub(recent[0].At)
	if span < lookback/4 {
		return 0
	}
	used := 0.0
	for i, b := range recent[1:] {
		// A reset in between is not negative use: what the new period shows was used after it.
		if a := recent[i]; !a.ResetsAt.IsZero() && !a.ResetsAt.After(b.At) {
			used += b.Used
		} else {
			used += max(0, b.Used-a.Used)
		}
	}
	return used / span.Seconds()
}
