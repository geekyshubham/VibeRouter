package quota

import (
	"math"
	"slices"
	"strings"
	"time"
)

// The JSON below is the console's contract. See GET /quota and GET /quota/forecast.

type Report struct {
	GeneratedAt     time.Time       `json:"generated_at"`
	Checking        bool            `json:"checking"`
	IntervalMinutes int             `json:"interval_minutes"`
	Accounts        []AccountReport `json:"accounts"`
}

type AccountReport struct {
	AuthIndex   string         `json:"auth_index"`
	Name        string         `json:"name"`
	Provider    string         `json:"provider"`
	State       string         `json:"state"`
	Message     string         `json:"message"`
	CheckedAt   *time.Time     `json:"checked_at"`
	NextCheckAt *time.Time     `json:"next_check_at"`
	Plan        *Plan          `json:"plan"`
	Headline    *Headline      `json:"headline"`
	Windows     []WindowReport `json:"windows"`
	Groups      []GroupReport  `json:"groups"`
	SavedResets *ResetsReport  `json:"saved_resets"`
	Start       *StartReport   `json:"start"` // null without a 5-hour limit that can be started
}

type Headline struct {
	GroupID  string `json:"group_id"`
	WindowID string `json:"window_id"`
}

type WindowReport struct {
	ID            string     `json:"id"`
	Label         string     `json:"label"`
	Unit          string     `json:"unit"`
	UsedPercent   float64    `json:"used_percent"`
	Used          *float64   `json:"used"`
	Total         *float64   `json:"total"`
	PeriodMinutes *int       `json:"period_minutes"`
	ResetsAt      *time.Time `json:"resets_at"`
	RunsOutAt     *time.Time `json:"runs_out_at"`
	Optional      bool       `json:"optional"`
	Note          string     `json:"note"`
}

type GroupReport struct {
	ID       string         `json:"id"`
	Title    string         `json:"title"`
	Subtitle string         `json:"subtitle"`
	Message  string         `json:"message"`
	Windows  []WindowReport `json:"windows"`
}

type ResetsReport struct {
	Available     int        `json:"available"`
	UsableNow     bool       `json:"usable_now"`
	NextExpiresAt *time.Time `json:"next_expires_at"`
	UseURL        string     `json:"use_url"`
}

// moment is nil for an unknown time. Seconds are exact enough.
func moment(at time.Time) *time.Time {
	if at.IsZero() {
		return nil
	}
	at = at.UTC().Truncate(time.Second)
	return &at
}

func round(value float64) float64 { return math.Round(value*100) / 100 }

// Report answers from memory. It never waits for a provider, and tells the service that
// someone is looking.
func (s *Service) Report() Report {
	now := s.opt.Now()
	accounts := sortedAccounts(s.opt.Accounts())
	s.viewedNow(now)
	s.mu.Lock()
	defer s.mu.Unlock()
	out := Report{
		GeneratedAt: *moment(now), Checking: !s.quiet(),
		IntervalMinutes: int(s.opt.Interval() / time.Minute), Accounts: []AccountReport{},
	}
	for _, account := range accounts {
		out.Accounts = append(out.Accounts, s.report(account, now))
	}
	return out
}

// current returns the entry of an account without creating or changing it.
func (s *Service) current(account Account) *accountState {
	if st := s.accounts[account.ID]; st != nil && st.Identity == account.Identity {
		return st
	}
	return nil
}

func (s *Service) report(account Account, now time.Time) AccountReport {
	st := s.current(account)
	out := AccountReport{
		AuthIndex: account.Index, Name: account.Name, Provider: account.Provider, State: st.status(account),
		Windows: []WindowReport{}, Groups: []GroupReport{},
	}
	if st == nil {
		return out
	}
	if st.Last != nil && st.Last.Plan != (Plan{}) {
		plan := st.Last.Plan
		out.Plan = &plan
	}
	if out.State == stateOff || out.State == stateUnsupported {
		return out
	}
	out.Message = st.Message
	out.CheckedAt = moment(st.Tried)
	next := s.nextCheck(account, st)
	if next.Before(now) {
		next = now
	}
	out.NextCheckAt = moment(next)
	snapshot := st.shown()
	if snapshot == nil {
		return out
	}
	out.CheckedAt = moment(snapshot.At) // when these numbers were read
	view := func(group string, windows []Window) []WindowReport {
		shown := []WindowReport{}
		for _, w := range windows {
			shown = append(shown, w.report(now, s.pace.runsOutAt(account.ID, place{group, w}, now)))
		}
		return shown
	}
	out.Windows = view("", snapshot.Windows)
	for _, g := range snapshot.Groups {
		out.Groups = append(out.Groups, GroupReport{ID: g.ID, Title: g.Title, Subtitle: g.Subtitle, Windows: view(g.ID, g.Windows)})
	}
	if top, ok := snapshot.headline(account.Provider, now); ok {
		out.Headline = &Headline{GroupID: top.group, WindowID: top.window.ID}
	}
	if r := snapshot.Resets; r != nil {
		out.SavedResets = &ResetsReport{Available: r.Available, UsableNow: r.UsableNow, NextExpiresAt: moment(r.NextExpiresAt), UseURL: r.UseURL}
	}
	out.Start = s.startReport(account, st, now)
	return out
}

func (w Window) report(now, runsOut time.Time) WindowReport {
	out := WindowReport{
		ID: w.ID, Label: w.Label, Unit: unitPercent, UsedPercent: round(w.used(now)),
		ResetsAt: moment(w.ResetsAt), RunsOutAt: moment(runsOut), Optional: w.optional(), Note: w.Note,
	}
	if w.Unit != "" {
		out.Unit = w.Unit
		used, total := round(w.Used), round(w.Total)
		if w.hasReset(now) {
			used = 0
		}
		out.Used, out.Total = &used, &total
	}
	if w.Minutes > 0 {
		out.PeriodMinutes = &w.Minutes
	}
	return out
}

const (
	forecastDays = 7
	paceHours    = 6
	historyDays  = 3
)

type Forecast struct {
	GeneratedAt time.Time          `json:"generated_at"`
	HorizonDays int                `json:"horizon_days"`
	Providers   []ProviderForecast `json:"providers"`
}

type ProviderForecast struct {
	Provider   string         `json:"provider"`
	Accounts   int            `json:"accounts"`
	NotCounted map[string]int `json:"not_counted"`
	Short      *PoolReport    `json:"short"`
	Long       *LongPool      `json:"long"`
}

type PoolReport struct {
	Title       string     `json:"title"`
	LeftPercent float64    `json:"left_percent"`
	NextReset   *PoolReset `json:"next_reset"`
}

type PoolReset struct {
	At        time.Time `json:"at"`
	LeftAfter float64   `json:"left_after"`
}

type LongPool struct {
	PoolReport
	PacePercentPerHour *float64   `json:"pace_percent_per_hour"`
	EmptyAt            *time.Time `json:"empty_at"`
	History            [][2]any   `json:"history"`
	Projection         [][2]any   `json:"projection"`
}

// Forecast adds up each provider's accounts and says whether they last.
func (s *Service) Forecast() Forecast {
	now := s.opt.Now()
	accounts := sortedAccounts(s.opt.Accounts())
	s.viewedNow(now)
	s.mu.Lock()
	defer s.mu.Unlock()
	out := Forecast{GeneratedAt: *moment(now), HorizonDays: forecastDays, Providers: []ProviderForecast{}}
	byProvider := map[string][]Account{}
	for _, account := range accounts {
		byProvider[account.Provider] = append(byProvider[account.Provider], account)
	}
	for provider, list := range byProvider {
		one := ProviderForecast{Provider: provider, NotCounted: map[string]int{}}
		var snapshots []Snapshot
		for _, account := range list {
			st := s.current(account)
			switch state := st.status(account); state {
			case stateOK, stateStale:
				snapshots = append(snapshots, *st.shown())
			case stateNeedsSignIn, stateError, stateChecking:
				one.NotCounted[state]++
			}
		}
		if one.Accounts = len(snapshots); one.Accounts == 0 {
			continue
		}
		if short, _, ok := poolOf(provider, snapshots, true, now); ok {
			one.Short = &short
		}
		if long, pooled, ok := poolOf(provider, snapshots, false, now); ok {
			report := s.outlook(provider, long, pooled, now)
			one.Long = &report
		}
		out.Providers = append(out.Providers, one)
	}
	slices.SortFunc(out.Providers, func(a, b ProviderForecast) int { return strings.Compare(a.Provider, b.Provider) })
	return out
}

// poolOf takes the accounts together for their short limits (up to a day) or the long ones.
func poolOf(provider string, snapshots []Snapshot, short bool, now time.Time) (PoolReport, []poolAccount, bool) {
	fits := func(w Window) bool { return (w.Minutes > 0 && w.Minutes <= oneDay) == short }
	var accounts []poolAccount
	var titles []string
	for _, snapshot := range snapshots {
		top, ok := snapshot.headline(provider, now)
		if !ok || !fits(top.window) {
			ok = false
			for _, at := range snapshot.places() {
				if fits(at.window) && !at.window.optional() && (!ok || at.window.used(now) > top.window.used(now)) {
					top, ok = at, true
				}
			}
		}
		if !ok {
			continue
		}
		accounts = append(accounts, poolAccount{left: 100 - top.window.used(now), resetsAt: top.window.ResetsAt, period: periodOf(top.window)})
		if !slices.Contains(titles, top.window.Label) {
			titles = append(titles, top.window.Label)
		}
	}
	if len(accounts) == 0 {
		return PoolReport{}, nil, false
	}
	out := PoolReport{Title: "Weekly and longer limits"}
	if short {
		out.Title = "Limits that reset within a day"
	}
	if len(titles) == 1 {
		out.Title = titles[0]
	}
	left, next := 0.0, time.Time{}
	for _, a := range accounts {
		left += a.left
		if a.resetsAt.After(now) && (next.IsZero() || a.resetsAt.Before(next)) {
			next = a.resetsAt
		}
	}
	if !next.IsZero() {
		after := left
		for _, a := range accounts {
			// Resets within a minute of each other are one event to the reader.
			if !a.resetsAt.IsZero() && a.resetsAt.Sub(next).Abs() < time.Minute {
				after += 100 - a.left
			}
		}
		out.NextReset = &PoolReset{At: *moment(next), LeftAfter: round(after / float64(len(accounts)))}
	}
	out.LeftPercent = round(left / float64(len(accounts)))
	return out, accounts, true
}

func (s *Service) outlook(provider string, pool PoolReport, accounts []poolAccount, now time.Time) LongPool {
	count := float64(len(accounts))
	out := LongPool{PoolReport: pool, History: [][2]any{}, Projection: [][2]any{}}
	add := func(to *[][2]any, at time.Time, left float64) { *to = append(*to, [2]any{*moment(at), round(left)}) }
	for _, one := range s.pools[provider] {
		if one.Capacity > 0 && now.Sub(one.At) <= historyDays*24*time.Hour && !one.At.After(now) {
			add(&out.History, one.At, one.Left/one.Capacity*100)
		}
	}
	add(&out.History, now, pool.LeftPercent)
	burn, ok := burnPerHour(s.pools[provider], paceHours*time.Hour, now)
	if !ok {
		return out
	}
	pace := round(burn / count)
	out.PacePercentPerHour = &pace
	if burn <= 0 {
		return out
	}
	ahead := project(accounts, burn, now, forecastDays*24*time.Hour)
	out.EmptyAt = moment(ahead.emptyAt)
	var kept time.Time
	for i, p := range ahead.points {
		// One point an hour draws the same line. Both sides of a reset are kept.
		step := (i > 0 && ahead.points[i-1].at.Equal(p.at)) || (i+1 < len(ahead.points) && ahead.points[i+1].at.Equal(p.at))
		if step || i == 0 || i == len(ahead.points)-1 || p.at.Sub(kept) >= time.Hour {
			add(&out.Projection, p.at, p.left/count)
			kept = p.at
		}
	}
	return out
}
