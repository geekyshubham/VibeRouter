package usageledger

import (
	"sort"
	"time"
)

// Figures are the totals of a group of attempts.
type Figures struct {
	Requests       int64 // answered
	Failed         int64
	Tokens         Tokens
	UnpricedTokens int64 // of models without a list price, not in CostUSD
	CostUSD        float64
}

func (f *Figures) add(r *row) {
	f.Requests += int64(r.requests)
	f.Failed += int64(r.failed)
	f.Tokens.Input += r.tokens.Input
	f.Tokens.CacheRead += r.tokens.CacheRead
	f.Tokens.CacheWrite += r.tokens.CacheWrite
	f.Tokens.Output += r.tokens.Output
	f.UnpricedTokens += r.unpriced
	f.CostUSD += r.cost
}

// Add joins two groups.
func (f *Figures) Add(other Figures) {
	f.Requests += other.Requests
	f.Failed += other.Failed
	f.Tokens.Input += other.Tokens.Input
	f.Tokens.CacheRead += other.Tokens.CacheRead
	f.Tokens.CacheWrite += other.Tokens.CacheWrite
	f.Tokens.Output += other.Tokens.Output
	f.UnpricedTokens += other.UnpricedTokens
	f.CostUSD += other.CostUSD
}

// Group is the total of one account, provider and model in one step of time.
type Group struct {
	Step     int // position in the steps that were asked for
	Account  string
	Label    string
	Provider string
	Model    string
	Figures
}

// Sum adds up the attempts between steps[i] and steps[i+1] for every i. Steps are times in
// ascending order, on a quarter of an hour. It reads only memory.
func (l *Ledger) Sum(steps []time.Time) []Group {
	if len(steps) < 2 {
		return nil
	}
	edges := make([]int64, len(steps))
	for i, step := range steps {
		edges[i] = step.Unix() / slotSeconds
	}
	first, end := edges[0], edges[len(edges)-1]

	type groupKey struct {
		step   int
		series uint32
	}
	l.mu.RLock()
	defer l.mu.RUnlock()
	totals := map[groupKey]*Figures{}
	step := 0
	for _, d := range l.days {
		if len(d.rows) == 0 || d.max < first || d.min >= end {
			continue
		}
		for i := range d.rows {
			r := &d.rows[i]
			if r.slot < first || r.slot >= end {
				continue
			}
			if r.slot < edges[step] || r.slot >= edges[step+1] {
				step = sort.Search(len(edges), func(i int) bool { return edges[i] > r.slot }) - 1
			}
			key := groupKey{step, r.series}
			f := totals[key]
			if f == nil {
				f = &Figures{}
				totals[key] = f
			}
			f.add(r)
		}
	}
	groups := make([]Group, 0, len(totals))
	for key, f := range totals {
		s := l.series[key.series]
		groups = append(groups, Group{Step: key.step, Account: s.Account, Label: l.labels[s.Account], Provider: s.Provider, Model: s.Model, Figures: *f})
	}
	sort.Slice(groups, func(i, j int) bool {
		a, b := &groups[i], &groups[j]
		switch {
		case a.Step != b.Step:
			return a.Step < b.Step
		case a.Provider != b.Provider:
			return a.Provider < b.Provider
		case a.Model != b.Model:
			return a.Model < b.Model
		}
		return a.Account < b.Account
	})
	return groups
}

// Span is the time of the first and the last attempt, to a quarter of an hour, and when the
// history last changed. False when nothing is recorded.
func (l *Ledger) Span() (first, last, updated time.Time, ok bool) {
	l.mu.RLock()
	defer l.mu.RUnlock()
	for _, d := range l.days {
		if len(d.rows) == 0 {
			continue
		}
		from, to := time.Unix(d.min*slotSeconds, 0), time.Unix(d.max*slotSeconds, 0)
		if !ok || from.Before(first) {
			first = from
		}
		if !ok || to.After(last) {
			last = to
		}
		ok = true
	}
	return first, last, l.updatedAt, ok
}

// StartOfDay is the first moment of a calendar day, also where the clock changes at midnight.
func StartOfDay(year int, month time.Month, dayOfMonth int, zone *time.Location) time.Time {
	const slot = slotSeconds * time.Second
	want := time.Date(year, month, dayOfMonth, 12, 0, 0, 0, time.UTC)
	at := time.Date(year, month, dayOfMonth, 0, 0, 0, 0, zone)
	before := func(t time.Time) bool {
		y, m, d := t.In(zone).Date()
		return time.Date(y, m, d, 12, 0, 0, 0, time.UTC).Before(want)
	}
	for before(at) { // midnight was skipped
		at = at.Add(slot)
	}
	for !before(at.Add(-slot)) { // midnight came twice
		at = at.Add(-slot)
	}
	return at
}

// Days are the starts of every day from the first to the last, and the end of the last.
func Days(from, to time.Time, zone *time.Location) []time.Time {
	var steps []time.Time
	for d := from; !d.After(to.AddDate(0, 0, 1)); d = d.AddDate(0, 0, 1) {
		steps = append(steps, StartOfDay(d.Year(), d.Month(), d.Day(), zone))
	}
	return steps
}

// Hours are the starts of every local hour between two times, and the end.
func Hours(from, to time.Time, zone *time.Location) []time.Time {
	steps := []time.Time{from}
	at := from
	for {
		// The next moment the local clock shows minute 0, also when it changes by half an hour.
		at = at.Add(slotSeconds * time.Second)
		for at.Before(to) && at.In(zone).Minute() != 0 {
			at = at.Add(slotSeconds * time.Second)
		}
		if !at.Before(to) {
			return append(steps, to)
		}
		steps = append(steps, at)
	}
}
