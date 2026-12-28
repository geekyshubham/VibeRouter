package quota

import (
	"math"
	"testing"
	"time"
)

// Ported from UsageForecastTests.swift and QuotaPoolTests.swift.

var testNow = time.Unix(1_800_000_000, 0).UTC()

func fiveHour(used, resetsIn float64) Window {
	return Window{ID: "five_hour", Label: "5-hour", UsedPercent: used, Minutes: fiveHours, ResetsAt: testNow.Add(time.Duration(resetsIn * float64(time.Hour)))}
}

func (p pace) add(account string, w Window, minutesAgo float64) {
	p.record(account, Snapshot{Windows: []Window{w}, At: testNow.Add(-time.Duration(minutesAgo * float64(time.Minute)))})
}

func (p pace) hoursLeft(account string, w Window) float64 {
	at := p.runsOutAt(account, place{window: w}, testNow)
	if at.IsZero() {
		return -1
	}
	return at.Sub(testNow).Hours()
}

func TestSteadyUseGivesATime(t *testing.T) {
	p := pace{}
	for step := range 11 {
		p.add("a", fiveHour(40+float64(step), 4), 50-float64(step)*5)
	}
	if got := p.hoursLeft("a", fiveHour(50, 5)); !near(got, 50.0/12) {
		t.Fatalf("hours left = %v", got)
	}
	if p.hoursLeft("a", fiveHour(50, 3)) != -1 {
		t.Fatal("it resets first")
	}
	if p.hoursLeft("b", fiveHour(50, 5)) != -1 {
		t.Fatal("another account has no readings")
	}
}

func TestTooLittleHistoryOrNoUseGivesNothing(t *testing.T) {
	p := pace{}
	if p.hoursLeft("a", fiveHour(50, 4)) != -1 {
		t.Fatal("no readings at all")
	}
	p.add("a", fiveHour(40, 4), 10)
	p.add("a", fiveHour(50, 4), 0)
	if p.hoursLeft("a", fiveHour(50, 4)) != -1 {
		t.Fatal("ten minutes say nothing about the next hours")
	}
	p.add("idle", fiveHour(30, 4), 40)
	p.add("idle", fiveHour(30, 4), 0)
	if p.hoursLeft("idle", fiveHour(30, 4)) != -1 || p.hoursLeft("idle", fiveHour(100, 4)) != -1 {
		t.Fatal("not in use, or used up already")
	}
}

func TestAResetIsNotNegativeUse(t *testing.T) {
	p := pace{}
	p.add("a", fiveHour(80, -0.5), 50)
	p.add("a", fiveHour(90, -0.5), 35)
	p.add("a", fiveHour(5, 4.5), 20)
	p.add("a", fiveHour(25, 4.5), 0)
	if got := p.hoursLeft("a", fiveHour(25, 4.5)); !near(got, 75.0/42) {
		t.Fatalf("hours left = %v", got)
	}
}

func TestFrequentChecksStillBuildHistory(t *testing.T) {
	p := pace{}
	for minute := range 51 {
		p.add("a", fiveHour(float64(minute), 4.5), 50-float64(minute))
	}
	if got := p.hoursLeft("a", fiveHour(50, 4.5)); !near(got, 50.0/60) {
		t.Fatalf("hours left = %v", got)
	}
	if n := len(p["a"]["|five_hour"]); n > 15 {
		t.Fatalf("%d readings kept", n)
	}
}

func TestGroupsWithTheSameLimitNamesAreKeptApart(t *testing.T) {
	p := pace{}
	add := func(idle, busy, minutesAgo float64) {
		p.record("a", Snapshot{At: testNow.Add(-time.Duration(minutesAgo) * time.Minute), Groups: []Group{
			{ID: "go", Windows: []Window{fiveHour(idle, 4.5)}}, {ID: "team", Windows: []Window{fiveHour(busy, 4.5)}},
		}})
	}
	add(10, 40, 30)
	add(10, 60, 0)
	if at := p.runsOutAt("a", place{"go", fiveHour(10, 4.5)}, testNow); !at.IsZero() {
		t.Fatalf("the idle workspace runs out at %v", at)
	}
	if at := p.runsOutAt("a", place{"team", fiveHour(60, 4.5)}, testNow); !near(at.Sub(testNow).Hours(), 1) {
		t.Fatalf("the busy workspace runs out at %v", at)
	}
}

func codexSnapshot(session, weekly float64) Snapshot {
	return Snapshot{At: testNow, Windows: []Window{
		{ID: "session", Label: "5-hour", UsedPercent: session, Minutes: fiveHours, ResetsAt: testNow.Add(2 * time.Hour)},
		{ID: "weekly", Label: "Weekly", UsedPercent: weekly, Minutes: oneWeek, ResetsAt: testNow.Add(72 * time.Hour)},
	}}
}

func share(t *testing.T, provider string, s Snapshot, now time.Time) poolAccount {
	t.Helper()
	a, ok := poolAccountOf(provider, s, now)
	if !ok {
		t.Fatal("no share")
	}
	return a
}

func TestTheFiveHourLimitCountsUntilItResets(t *testing.T) {
	a := share(t, "codex", codexSnapshot(91, 34), testNow)
	if a.usable() != 9 || a.left != 66 {
		t.Fatalf("%+v", a)
	}
	ahead := project([]poolAccount{a}, 1, testNow, 6*time.Hour)
	if ahead.points[0].left != 9 {
		t.Fatalf("%+v", ahead.points[0])
	}
	for _, p := range ahead.points {
		if p.at.Equal(testNow.Add(2*time.Hour)) && p.left > 9 && !near(p.left, 64) {
			t.Fatalf("after the reset: %+v", p)
		}
	}
	if last := ahead.points[len(ahead.points)-1]; !near(last.left, 60) {
		t.Fatalf("after 6 hours: %+v", last)
	}
	if later := share(t, "codex", codexSnapshot(91, 34), testNow.Add(3*time.Hour)); later.usable() != 66 {
		t.Fatalf("the 5-hour limit has reset since the check: %+v", later)
	}
}

func TestAnAccountOutOfItsFiveHourLimitIsEmptyNow(t *testing.T) {
	both := []poolAccount{share(t, "codex", codexSnapshot(100, 34), testNow), share(t, "codex", codexSnapshot(0, 50), testNow)}
	ahead := project(both, 10, testNow, time.Hour)
	if ahead.points[0].left != 50 || !near(ahead.points[len(ahead.points)-1].left, 40) || !ahead.emptyAt.IsZero() {
		t.Fatalf("%+v", ahead)
	}
	if empty := project(both[1:], 10, testNow, 24*time.Hour); !near(empty.emptyAt.Sub(testNow).Hours(), 5) {
		t.Fatalf("empty at %v", empty.emptyAt)
	}
}

func TestExtraUsageAndOtherGooglePoolsDoNotEmptyAnAccount(t *testing.T) {
	extra := Snapshot{Windows: []Window{{Label: "Weekly", UsedPercent: 20, Minutes: oneWeek}, {Label: extraUsageLabel, UsedPercent: 100}}}
	if a := share(t, "claude", extra, testNow); a.usable() != 80 {
		t.Fatalf("%+v", a)
	}
	group := func(name string, used float64) Group {
		return Group{ID: name, Title: name, Windows: []Window{{Label: name + " · Weekly", UsedPercent: used, Minutes: oneWeek}}}
	}
	if a := share(t, "antigravity", Snapshot{Groups: []Group{group("Claude/GPT", 100), group("Gemini", 30)}}, testNow); a.usable() != 70 {
		t.Fatalf("%+v", a)
	}
}

func TestUseIsMeasuredOnTheLongestLimit(t *testing.T) {
	var all []sample
	for step := range 11 {
		at := testNow.Add(time.Duration(step*6-60) * time.Minute)
		all = addSample(all, []poolAccount{share(t, "codex", codexSnapshot(50+float64(step)*4, 10+float64(step)), at)}, at)
	}
	if last := all[len(all)-1]; last.Left != 10 {
		t.Fatalf("%+v", last)
	}
	if burn, ok := burnPerHour(all, 3*time.Hour, testNow); !ok || !near(burn, 10) {
		t.Fatalf("burn = %v %v", burn, ok)
	}
	if _, ok := burnPerHour(all[len(all)-2:], 3*time.Hour, testNow); ok {
		t.Fatal("six minutes are not enough")
	}
}

func TestFrequentChecksKeepAddingSamplesAndOldOnesAreThinned(t *testing.T) {
	var all []sample
	account := []poolAccount{share(t, "codex", codexSnapshot(0, 5), testNow)}
	end := testNow.Add(72 * time.Hour)
	for at := testNow; !at.After(end); at = at.Add(3 * time.Minute) {
		all = addSample(all, account, at)
	}
	recent := len(filter(all, func(s sample) bool { return end.Sub(s.At) <= 24*time.Hour }))
	if old := len(all) - recent; recent <= 200 || old >= 110 || old == 0 {
		t.Fatalf("%d recent and %d old samples", recent, old)
	}
	if math.Abs(all[len(all)-1].At.Sub(end).Seconds()) > 1 {
		t.Fatal("the newest sample is missing")
	}
}
