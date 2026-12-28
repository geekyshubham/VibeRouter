package quota

import (
	"slices"
	"time"
)

// poolAccount is one account's share of all the accounts of a provider. The longest limit
// decides how fast the pool drains over days. A shorter one, such as the 5-hour limit, holds
// the account back until it resets.
type poolAccount struct {
	left     float64 // percent of the longest limit
	resetsAt time.Time
	period   time.Duration
	shorter  []shorterLimit
}

type shorterLimit struct {
	left     float64
	resetsAt time.Time
}

// usable is what the tightest of all limits leaves.
func (a poolAccount) usable() float64 {
	left := a.left
	for _, limit := range a.shorter {
		left = min(left, limit.left)
	}
	return max(0, left)
}

func poolAccountOf(provider string, s Snapshot, now time.Time) (poolAccount, bool) {
	if !independentPools(provider) || len(s.Groups) == 0 {
		var all []Window
		for _, at := range s.places() {
			all = append(all, at.window)
		}
		return poolAccountFrom(all, now)
	}
	// Google's own pool stands for the account, as in its headline.
	for _, g := range s.Groups {
		if slices.ContainsFunc(g.Windows, Window.isGoogle) {
			return poolAccountFrom(g.Windows, now)
		}
	}
	best, found := poolAccount{}, false
	for _, g := range s.Groups {
		if a, ok := poolAccountFrom(g.Windows, now); ok && (!found || a.usable() > best.usable()) {
			best, found = a, true
		}
	}
	return best, found
}

func poolAccountFrom(all []Window, now time.Time) (poolAccount, bool) {
	windows := filter(all, func(w Window) bool { return !w.optional() })
	if len(windows) == 0 {
		return poolAccount{}, false
	}
	longest := windows[0]
	for _, w := range windows[1:] {
		if w.Minutes > longest.Minutes || (w.Minutes == longest.Minutes && w.used(now) > longest.used(now)) {
			longest = w
		}
	}
	out := poolAccount{left: 100 - longest.used(now), resetsAt: longest.ResetsAt, period: periodOf(longest)}
	for _, w := range windows {
		if w.Minutes > 0 && w.Minutes < longest.Minutes && !w.hasReset(now) {
			out.shorter = append(out.shorter, shorterLimit{100 - w.used(now), w.ResetsAt})
		}
	}
	return out, true
}

func periodOf(w Window) time.Duration {
	if w.Minutes <= 0 {
		return oneWeek * time.Minute
	}
	return time.Duration(w.Minutes) * time.Minute
}

// sample is what all accounts of a provider had left at one moment, in percent added up.
type sample struct {
	At       time.Time `json:"at"`
	Left     float64   `json:"left"`
	Capacity float64   `json:"capacity"`
	// The same sum over the longest limits alone. Use is measured on this one, because 5-hour
	// limits empty and fill up several times a day.
	Longest float64 `json:"longest"`
}

const (
	sampleInterval    = 5 * time.Minute
	oldSampleInterval = 30 * time.Minute
	sampleRetention   = 14 * 24 * time.Hour
)

func addSample(all []sample, accounts []poolAccount, now time.Time) []sample {
	next := sample{At: now, Capacity: float64(len(accounts) * 100)}
	for _, a := range accounts {
		next.Left += a.usable()
		next.Longest += a.left
	}
	lastBucket := int64(-1)
	all = slices.DeleteFunc(slices.Clone(all), func(s sample) bool {
		age := now.Sub(s.At)
		if age >= sampleRetention {
			return true
		}
		if age <= 24*time.Hour {
			return false
		}
		bucket := s.At.Unix() / int64(oldSampleInterval/time.Second)
		repeated := bucket == lastBucket
		lastBucket = bucket
		return repeated
	})
	// Measured from the sample before the last: replacing the last one at every check would
	// move it along for good and never add another.
	if n := len(all); n > 1 && all[n-1].Capacity == next.Capacity && now.Sub(all[n-2].At) < sampleInterval {
		all = all[:n-1]
	}
	return append(all, next)
}

// burnPerHour is the percent drained per hour, added up over the accounts. It reports false
// with less than 10 minutes of readings. A rise is not negative use, and steps where an account
// came or went are skipped.
func burnPerHour(all []sample, over time.Duration, now time.Time) (float64, bool) {
	start := now.Add(-over)
	first := 0
	for i, s := range all {
		if s.At.Before(start) {
			first = i // the last one before the start is the baseline
		}
	}
	series := filter(all[min(first, len(all)):], func(s sample) bool { return !s.At.After(now) })
	if len(series) < 2 {
		return 0, false
	}
	span := series[len(series)-1].At.Sub(series[0].At)
	if span < 10*time.Minute {
		return 0, false
	}
	drained := 0.0
	for i, b := range series[1:] {
		if a := series[i]; a.Capacity == b.Capacity {
			drained += max(0, a.Longest-b.Longest)
		}
	}
	return drained / span.Hours(), true
}

type point struct {
	at   time.Time
	left float64
}

type projection struct {
	points  []point
	emptyAt time.Time // every account empty at once
}

// project drains the accounts evenly from now on and fills each one up when it resets. A
// shorter limit caps its account until that limit resets.
func project(accounts []poolAccount, burn float64, now time.Time, horizon time.Duration) projection {
	const step = 15 * time.Minute
	if len(accounts) == 0 {
		return projection{}
	}
	accounts = slices.Clone(accounts)
	for i := range accounts {
		a := &accounts[i]
		a.left, a.shorter = clamp(a.left), slices.Clone(a.shorter)
		if late := now.Sub(a.resetsAt); !a.resetsAt.IsZero() && late >= 0 {
			a.resetsAt = a.resetsAt.Add((late/a.period + 1) * a.period)
		}
	}
	total := func() float64 {
		sum := 0.0
		for _, a := range accounts {
			sum += a.usable()
		}
		return sum
	}
	out := projection{points: []point{{now, total()}}}
	if burn = max(0, burn); burn > 0 && total() <= 0 {
		out.emptyAt = now
	}
	drain := func(from, to time.Time) {
		amount := burn * to.Sub(from).Hours()
		if amount <= 0 {
			return
		}
		var open []*poolAccount
		available := 0.0
		for i := range accounts {
			if accounts[i].usable() > 1e-9 {
				open = append(open, &accounts[i])
				available += accounts[i].left
			}
		}
		if out.emptyAt.IsZero() && available > 0 && available <= amount {
			out.emptyAt = from.Add(time.Duration(available / burn * float64(time.Hour)))
		}
		for amount > 1e-9 {
			open = filter(open, func(a *poolAccount) bool { return a.left > 1e-9 })
			if len(open) == 0 {
				return
			}
			share := amount / float64(len(open))
			for _, a := range open {
				take := min(a.left, share)
				a.left -= take
				amount -= take
			}
		}
	}
	end := now.Add(horizon)
	for t := now; t.Before(end); {
		event, reset := t.Add(step), false
		if event.After(end) {
			event = end
		}
		sooner := func(at time.Time) {
			if at.After(t) && !at.After(event) {
				event, reset = at, true
			}
		}
		for _, a := range accounts {
			sooner(a.resetsAt)
			for _, limit := range a.shorter {
				sooner(limit.resetsAt)
			}
		}
		drain(t, event)
		out.points = append(out.points, point{event, total()})
		if reset {
			for i := range accounts {
				a := &accounts[i]
				a.shorter = slices.DeleteFunc(a.shorter, func(limit shorterLimit) bool {
					return !limit.resetsAt.IsZero() && !limit.resetsAt.After(event)
				})
				if a.resetsAt.Equal(event) {
					a.left, a.resetsAt = 100, event.Add(a.period)
				}
			}
			out.points = append(out.points, point{event, total()})
		}
		t = event
	}
	return out
}
