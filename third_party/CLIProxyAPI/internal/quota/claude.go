package quota

import (
	"slices"
	"strings"
	"sync"
	"time"
)

const claudeAPI = "https://api.anthropic.com/api/oauth"

const claudeCode = "claude-code/2.1.358"

var claudeHeaders = map[string]string{"anthropic-beta": "oauth-2025-04-20", "User-Agent": claudeCode}

func fetchClaude(c *check) (Snapshot, error) {
	answer, err := c.get(claudeAPI+"/usage", claudeHeaders)
	if err != nil {
		return Snapshot{}, err
	}
	if answer.refused() {
		return Snapshot{}, refusedError{answer.status}
	}
	usage := answer.object()
	if usage == nil {
		return Snapshot{}, noAnswer("Claude")
	}
	out := Snapshot{Windows: claudeWindows(usage), Plan: claudePlanFromAccount(c.account.Metadata)}
	if !slices.ContainsFunc(out.Windows, func(w Window) bool { return !w.unreadable }) {
		return out, nil
	}
	// Both come out of the budget of the usage endpoint itself, and neither changes often.
	if resets, ok := hourly(c, "resets", func() (*Resets, bool) { return fetchClaudeResets(c) }); ok {
		out.Resets = resets
	}
	if plan, ok := hourly(c, "plan", func() (Plan, bool) {
		profile, errProfile := c.get(claudeAPI+"/profile", claudeHeaders)
		if errProfile != nil {
			return Plan{}, false
		}
		return claudeProfilePlan(profile.object())
	}); ok {
		out.Plan = plan
	}
	return out, nil
}

// claudeWindows reads the named limits, then the ones that cover a single model, which newer
// responses carry only in the "limits" list.
func claudeWindows(usage object) []Window {
	var out []Window
	for _, named := range []struct {
		key, label string
		minutes    int
	}{
		{"five_hour", "5-hour", fiveHours}, {"seven_day", "Weekly", oneWeek},
		{"seven_day_opus", "Weekly (Opus)", oneWeek}, {"seven_day_sonnet", "Weekly (Sonnet)", oneWeek},
	} {
		window := child(usage, named.key)
		if window == nil {
			continue
		}
		used, ok := number(window, "utilization")
		w := percentWindow(named.label, named.minutes, when(text(window, "resets_at")), used, ok)
		w.ID = named.key
		out = append(out, w)
	}
	for _, limit := range children(usage, "limits") {
		scope := child(limit, "scope")
		name := text(child(scope, "model"), "display_name", "name", "id")
		if name == "" {
			name = text(scope, "model")
		}
		kind := strings.ToLower(text(limit, "group") + " " + text(limit, "kind"))
		label, minutes := "Limit", 0
		switch {
		case strings.Contains(kind, "session") || strings.Contains(kind, "five_hour"):
			label, minutes = "5-hour", fiveHours
		case strings.Contains(kind, "week") || strings.Contains(kind, "seven_day"):
			label, minutes = "Weekly", oneWeek
		case name == "":
			continue
		}
		if name != "" {
			label += " (" + name + ")"
		}
		if slices.ContainsFunc(out, func(w Window) bool { return strings.EqualFold(w.Label, label) }) {
			continue
		}
		used, ok := number(limit, "percent", "utilization")
		out = append(out, percentWindow(label, minutes, when(text(limit, "resets_at")), used, ok))
	}
	// Paid usage past the plan, in cents. Only when it is on and has a monthly cap.
	if extra := child(usage, "extra_usage"); flag(extra, "is_enabled") {
		limit, okLimit := number(extra, "monthly_limit")
		used, okUsed := number(extra, "used_credits")
		if okLimit && okUsed && limit > 0 {
			w := amountWindow(extraUsageLabel, unitUSD, used/100, limit/100)
			w.ID = "extra"
			out = append(out, w)
		}
	}
	return out
}

func claudeProfilePlan(profile object) (Plan, bool) {
	organization, account := child(profile, "organization"), child(profile, "account")
	subscription := ""
	if flag(account, "has_claude_max") {
		subscription = "max"
	} else if flag(account, "has_claude_pro") {
		subscription = "pro"
	}
	plan := claudePlan(claudePlanType(text(organization, "organization_type"), subscription), text(organization, "rate_limit_tier"))
	return plan, plan != Plan{}
}

func claudePlanFromAccount(saved object) Plan {
	return claudePlan(
		claudePlanType(text(saved, "organization_type", "organizationType"), text(saved, "subscriptionType", "subscription_type", "plan_type")),
		text(saved, "rate_limit_tier", "rateLimitTier"),
	)
}

func claudePlanType(candidates ...string) string {
	for _, raw := range candidates {
		if plan := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(raw)), "claude_"); plan != "" {
			return plan
		}
	}
	return ""
}

// claudePlan names a plan as claude.com does, without "Claude" in front, because the console shows
// it beside it. Since October 30, 2026 the plan of the 20x tier is called Ultra and the one of
// the 5x tier is just Max. The seats of a Team are called Standard and Premium; only a Premium
// seat has the 5x tier.
func claudePlan(plan, tier string) Plan {
	tier = strings.ToLower(tier)
	if plan == "" && strings.Contains(tier, "max") {
		plan = "max"
	}
	switch {
	case plan == "":
		return Plan{}
	case plan == "max" && strings.HasSuffix(tier, "20x"):
		return Plan{Type: plan, Label: "Ultra"}
	case plan == "team" && strings.HasSuffix(tier, "5x"):
		return Plan{Type: plan, Label: "Team Premium"}
	}
	return Plan{Type: plan, Label: capitalize(plan)}
}

// renamedPlans are names that older versions saved. An account that cannot be read right now
// would keep them.
var renamedPlans = map[string]string{
	"Max 20x": "Ultra", "Max 5x": "Max", "Team · 5x": "Team Premium", "Enterprise · 5x": "Enterprise", "Enterprise · 20x": "Enterprise",
}

// Saved resets. The two reads below list them; useClaudeReset uses one.

type claudeInventory struct {
	available int
	expires   time.Time
	// The provider told this sign-in that the reset can only be seen on claude.ai.
	webOnly bool
	usable  bool
	// What to send to use one: the program, and the grant when it has several.
	program, grant string
}

var claudeResetHeaders = map[string]string{"anthropic-beta": "oauth-2025-04-20", "x-app": "cli", "User-Agent": claudeCode}

func fetchClaudeResets(c *check) (*Resets, bool) {
	best := readClaudeInventory(c)
	if best == nil {
		return nil, false
	}
	if best.webOnly && best.available == 0 {
		return nil, true // there may be one, but this sign-in cannot tell
	}
	return &Resets{Available: best.available, UsableNow: best.usable, NextExpiresAt: best.expires, UseURL: "https://claude.ai/settings/usage"}, true
}

// readClaudeInventory returns nil when the provider did not say.
func readClaudeInventory(c *check) *claudeInventory {
	probe := func(query string) object {
		answer, err := c.get(claudeAPI+"/usage?"+query, claudeResetHeaders)
		if err != nil {
			return nil
		}
		return answer.object()
	}
	var anytime, wall object
	var both sync.WaitGroup
	both.Go(func() { anytime = probe("cedar_ember=1&skip_spend=1") })
	both.Go(func() { wall = probe("at_wall=1&skip_spend=1") })
	both.Wait()
	cedar, cedarOK := claudeField(anytime, "cedar_ember")
	wallCedar, wallCedarOK := claudeField(wall, "cedar_ember")
	juniper, juniperOK := claudeField(wall, "juniper_tide")
	return preferClaudeInventory(
		claudeResets(cedar, cedarOK, nil, false, c.now),
		claudeResets(wallCedar, wallCedarOK, juniper, juniperOK, c.now),
	)
}

// claudeField reports whether the provider answered about a field. A field that is missing from
// a real usage answer means "nothing there".
func claudeField(usage object, name string) (object, bool) {
	if usage == nil {
		return nil, false
	}
	raw, present := usage[name]
	if !present {
		_, five := usage["five_hour"]
		_, seven := usage["seven_day"]
		return nil, five || seven
	}
	if raw == nil {
		return nil, true
	}
	value, ok := raw.(object)
	return value, ok
}

func claudeResets(cedar object, cedarOK bool, juniper object, juniperOK bool, now time.Time) *claudeInventory {
	session := juniperOK && flag(juniper, "eligible") && flag(juniper, "available") && strings.EqualFold(text(juniper, "arm"), "reset")
	if !cedarOK && !session {
		return nil // unknown, which is not the same as none
	}
	out := &claudeInventory{}
	if cedarOK {
		cooling := when(text(cedar, "cooldown_until")).After(now)
		for _, grant := range children(cedar, "grants") {
			left := int(numberOr(grant, 0, "resets_left"))
			ends := when(text(grant, "ends_at"))
			if text(grant, "id") == "" || left <= 0 || flag(grant, "paused") ||
				when(text(grant, "starts_at")).After(now) || (!ends.IsZero() && !ends.After(now)) {
				continue
			}
			out.available += left
			if !ends.IsZero() && (out.expires.IsZero() || ends.Before(out.expires)) {
				out.expires = ends
			}
			if flag(cedar, "eligible") && flag(grant, "usable_now") && !cooling && text(cedar, "next_grant_id") == text(grant, "id") {
				out.usable, out.program, out.grant = true, claudeSavedGrant, text(grant, "id")
			}
		}
		out.webOnly = out.available == 0 && strings.EqualFold(text(cedar, "ineligible_reason"), "surface")
	}
	if session {
		out.available++
		if !out.usable {
			out.usable, out.program = true, claudeSessionReset
		}
	}
	return out
}

// preferClaudeInventory chooses between the reading for any time and the one for an account at
// its limit, where the usable resets are listed.
func preferClaudeInventory(anytime, wall *claudeInventory) *claudeInventory {
	switch {
	case anytime == nil:
		return wall
	case wall == nil:
		return anytime
	case wall.usable:
		return wall
	case anytime.usable:
		return anytime
	case wall.available > 0:
		return wall
	case anytime.available > 0 || anytime.webOnly:
		return anytime
	}
	return wall
}
