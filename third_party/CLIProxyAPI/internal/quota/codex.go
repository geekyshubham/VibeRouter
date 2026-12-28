package quota

import (
	"fmt"
	"math"
	"strings"
	"time"
)

const chatGPT = "https://chatgpt.com/backend-api"

func codexHeaders(workspace string) map[string]string {
	headers := map[string]string{"User-Agent": "Codex-Desktop/1.0", "originator": "Codex Desktop"}
	if workspace != "" {
		headers["ChatGPT-Account-Id"] = workspace
	}
	return headers
}

// membership is one workspace of a ChatGPT login.
type membership struct{ id, plan, name, structure string }

// fetchCodex reads the limits of the one workspace the token was issued for. Asking for another
// workspace with the same token returns the wrong limits, so the others are not shown.
func fetchCodex(c *check) (Snapshot, error) {
	workspace, tokenPlan := codexSeat(c)

	windows, usagePlan, err := codexUsage(c, workspace)
	if err != nil {
		return Snapshot{}, err
	}
	var seat membership
	memberships, _ := hourly(c, "memberships", func() ([]membership, bool) { return codexMemberships(c) })
	for _, one := range memberships {
		if strings.EqualFold(one.id, workspace) {
			seat = one
		}
	}
	plan := chatGPTPlan(seat.structure, seat.name, usagePlan, seat.plan, tokenPlan)
	out := Snapshot{Windows: windows, Plan: Plan{Type: plan, Label: chatGPTTitle(plan, seat)}}
	if resets, ok := hourly(c, "resets", func() (*Resets, bool) { return codexResets(c, workspace) }); ok {
		out.Resets = resets
	}
	return out, nil
}

// codexSeat reads the workspace and the plan the token was issued for.
func codexSeat(c *check) (workspace, plan string) {
	issued := child(claims(c.token), "https://api.openai.com/auth")
	fromID := child(claims(text(c.account.Metadata, "id_token")), "https://api.openai.com/auth")
	workspace = text(issued, "chatgpt_account_id", "account_id")
	if workspace == "" {
		workspace = text(fromID, "chatgpt_account_id", "account_id")
	}
	if workspace == "" {
		workspace = text(c.account.Metadata, "account_id")
	}
	plan = text(issued, "chatgpt_plan_type")
	if plan == "" {
		plan = text(fromID, "chatgpt_plan_type")
	}
	return workspace, plan
}

func codexUsage(c *check, workspace string) ([]Window, string, error) {
	var refused, slow error
	for _, path := range []string{"/wham/usage", "/api/codex/usage"} {
		answer, err := c.get(chatGPT+path, codexHeaders(workspace))
		if err != nil {
			slow = err
			continue
		}
		if answer.refused() {
			refused = refusedError{answer.status}
			continue
		}
		usage := answer.object()
		if windows := codexWindows(usage, c.now); len(windows) > 0 {
			return windows, text(usage, "plan_type"), nil
		}
	}
	switch {
	case refused != nil:
		return nil, "", refused
	case slow != nil:
		return nil, "", slow
	}
	return nil, "", noAnswer("Codex")
}

func codexWindows(usage object, now time.Time) []Window {
	var out []Window
	add := func(limits object, key, fallback, name string) {
		window := child(limits, key)
		if len(window) == 0 {
			return
		}
		seconds := numberOr(window, 0, "limit_window_seconds")
		var resets time.Time
		if at, ok := number(window, "reset_at"); ok {
			resets = epoch(at)
		} else if after, ok := number(window, "reset_after_seconds"); ok {
			resets = now.Add(time.Duration(after) * time.Second).UTC()
		}
		used, ok := number(window, "used_percent")
		out = append(out, percentWindow(codexLabel(seconds, fallback, name), int(math.Ceil(seconds/60)), resets, used, ok))
	}
	limits := child(usage, "rate_limit")
	add(limits, "primary_window", "Session", "")
	add(limits, "secondary_window", "Weekly", "")
	before := len(out)
	add(child(usage, "code_review_rate_limit"), "primary_window", "", "")
	if len(out) > before {
		out[before].Label = "Code review"
	}
	for _, extra := range children(usage, "additional_rate_limits") {
		name := text(extra, "limit_name", "metered_feature")
		if name == "" {
			name = "Extra limit"
		}
		nested := child(extra, "rate_limit")
		add(nested, "primary_window", "", name)
		add(nested, "secondary_window", "Weekly", name)
	}
	return out
}

// codexLabel names a limit by its length, because ChatGPT Go's first limit is monthly and not
// a 5-hour one.
func codexLabel(seconds float64, fallback, name string) string {
	period := ""
	switch hours := seconds / 3600; {
	case hours <= 0:
	case hours <= 6:
		period = fmt.Sprintf("Session (%dh)", int(max(1, math.Round(hours))))
	case hours <= 8*24:
		period = "Weekly"
	case hours <= 40*24:
		period = "Monthly"
	}
	if period == "" {
		period = fallback
	}
	if name == "" || period == "" {
		return name + period
	}
	return name + " · " + period
}

func codexMemberships(c *check) ([]membership, bool) {
	answer, err := c.get(chatGPT+"/wham/accounts/check", codexHeaders(""))
	if err != nil {
		return nil, false
	}
	root := answer.object()
	entries := children(root, "accounts")
	for _, entry := range child(root, "accounts") { // some versions send them keyed by id
		if account, ok := entry.(object); ok {
			entries = append(entries, account)
		}
	}
	if len(entries) == 0 {
		entries = children(root, "items")
	}
	if len(entries) == 0 {
		return nil, false
	}
	var out []membership
	for _, entry := range entries {
		nested := child(entry, "account")
		org := child(entry, "organization")
		if org == nil {
			org = child(nested, "organization")
		}
		first := func(from []object, keys ...string) string {
			for _, one := range from {
				if value := text(one, keys...); value != "" {
					return value
				}
			}
			return ""
		}
		one := membership{
			id:        first([]object{entry, nested}, "id", "account_id", "chatgpt_account_id"),
			plan:      first([]object{entry, nested, org}, "plan_type", "chatgpt_plan_type", "plan"),
			name:      first([]object{entry, nested}, "name", "organization_name", "workspace_name", "display_name"),
			structure: first([]object{entry, nested}, "structure", "account_structure", "kind", "account_type"),
		}
		if one.name == "" {
			one.name = text(org, "name", "title", "display_name")
		}
		if one.id != "" {
			out = append(out, one)
		}
	}
	return out, true
}

func codexResetHeaders(workspace string) map[string]string {
	headers := codexHeaders(workspace)
	headers["OpenAI-Beta"] = "codex-1"
	return headers
}

func codexResets(c *check, workspace string) (*Resets, bool) {
	headers := codexResetHeaders(workspace)
	answer, err := c.get(chatGPT+"/wham/rate-limit-reset-credits", headers)
	if err != nil {
		return nil, false
	}
	inventory := answer.object()
	if inventory == nil {
		return nil, false
	}
	return countResets(codexResetCredits(inventory, c.now)), true
}

func codexResetCredits(inventory object, now time.Time) []savedReset {
	var out []savedReset
	for _, credit := range children(inventory, "credits") {
		expires := when(text(credit, "expires_at", "expiresAt"))
		if !strings.EqualFold(text(credit, "status"), "available") || (!expires.IsZero() && !expires.After(now)) {
			continue
		}
		out = append(out, savedReset{id: text(credit, "id"), expires: expires})
	}
	return out
}

// ChatGPT plan names. A workspace seat often still carries the plan of the personal account in
// its token, so the strongest of all signals wins.

var chatGPTRank = map[string]int{
	"enterprise": 100, "business": 90, "team": 80, "edu": 70, "education": 70, "pro": 60,
	"prolite": 55, "plus": 50, "go": 40, "free": 10, "api_key": 5, "api-key": 5,
}

var chatGPTAliases = map[string]string{
	"chatgptplus": "plus", "plus_plan": "plus", "plus-plan": "plus",
	"chatgptpro": "pro", "pro20": "pro", "pro_20": "pro", "pro-20x": "pro", "pro20x": "pro",
	"pro5": "prolite", "pro_5": "prolite", "pro-5x": "prolite", "pro5x": "prolite", "pro-lite": "prolite", "pro_lite": "prolite",
	"chatgptteam": "team", "team_plan": "team",
	"chatgptenterprise": "enterprise", "enterprise_plan": "enterprise", "ent": "enterprise",
	"chatgptbusiness": "business", "self_serve_business": "business", "self-serve-business": "business",
	"chatgptgo": "go", "go_plan": "go",
}

func chatGPTPlan(structure, workspace string, signals ...string) string {
	best := ""
	for _, raw := range append(signals, inferChatGPTPlan(structure, workspace)) {
		plan := strings.ToLower(strings.TrimSpace(raw))
		plan = strings.NewReplacer("chatgpt_", "", "chatgpt-", "", " ", "_").Replace(plan)
		if alias := chatGPTAliases[plan]; alias != "" {
			plan = alias
		}
		if plan != "" && (best == "" || rankOf(plan) > rankOf(best)) {
			best = plan
		}
	}
	return best
}

func rankOf(plan string) int {
	if rank, ok := chatGPTRank[plan]; ok {
		return rank
	}
	return 20
}

func inferChatGPTPlan(structure, workspace string) string {
	hint := strings.ToLower(structure + " " + workspace)
	for _, known := range []struct{ word, plan string }{
		{"enterprise", "enterprise"}, {"business", "business"}, {"team", "team"}, {"workspace", "team"},
		{"edu", "edu"}, {"plus", "plus"},
	} {
		if strings.Contains(hint, known.word) {
			return known.plan
		}
	}
	return ""
}

func chatGPTTitle(plan string, seat membership) string {
	name := "ChatGPT"
	switch plan {
	case "":
	case "prolite":
		name += " Pro 5x"
	case "edu", "education":
		name += " Education"
	case "go", "plus", "pro", "team", "enterprise", "business", "free":
		name += " " + capitalize(plan)
	case "api_key", "api-key":
		name = "API Key"
	default:
		name = capitalize(plan)
	}
	switch {
	case seat.name != "":
		return name + " · " + seat.name
	case strings.EqualFold(seat.structure, "workspace"):
		return name + " (workspace)"
	case strings.EqualFold(seat.structure, "personal"):
		return name + " (personal)"
	}
	return name
}

// CodexPlan names the plan in a Codex sign-in, for accounts whose limits were not read yet.
func CodexPlan(planType string) Plan {
	plan := chatGPTPlan("", "", planType)
	if plan == "" {
		return Plan{}
	}
	return Plan{Type: plan, Label: chatGPTTitle(plan, membership{})}
}
