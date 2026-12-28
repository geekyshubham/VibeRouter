package quota

import (
	"fmt"
	"slices"
	"strings"
	"sync"
)

// Limits of providers that are used with an API key.

const keyAgent = "VibeRouter/1.0" // opencode.ai blocks the default client names

func fetchZai(c *check) (Snapshot, error) {
	var last error = noAnswer("Z.ai")
	for _, host := range []string{"https://api.z.ai", "https://open.bigmodel.cn"} {
		for _, authorization := range []string{"Bearer " + c.token, c.token} { // both styles are in use
			answer, err := c.get(host+"/api/monitor/usage/quota/limit", map[string]string{
				"Authorization": authorization, "Accept-Language": "en-US,en", "User-Agent": keyAgent,
			})
			if err != nil {
				last = err
				break
			}
			if answer.refused() {
				return Snapshot{}, refusedError{answer.status}
			}
			root := answer.object()
			if root == nil || !(flag(root, "success") || numberOr(root, 0, "code") == 200) {
				continue
			}
			data := child(root, "data")
			if data == nil {
				data = root
			}
			out := Snapshot{Windows: zaiWindows(children(data, "limits"))}
			if level := text(data, "level", "plan", "planType", "plan_type"); level != "" {
				out.Plan = Plan{Type: level, Label: "Coding Plan " + capitalize(level)}
			}
			return out, nil
		}
	}
	return Snapshot{}, last
}

func zaiWindows(limits []object) []Window {
	var fiveHour, weekly, tools, others []Window
	for _, limit := range limits {
		kind := strings.ToUpper(text(limit, "type"))
		unit, count := int(numberOr(limit, 0, "unit")), int(numberOr(limit, 0, "number"))
		used, ok := number(limit, "percentage")
		w := percentWindow("", 0, epoch(numberOr(limit, 0, "nextResetTime")), used, ok)
		switch {
		case kind == "TOKENS_LIMIT" && unit == 3 && count == 5:
			w.Label, w.Minutes = "5-hour", fiveHours
			fiveHour = []Window{w}
		case kind == "TOKENS_LIMIT" && unit == 6:
			w.Label, w.Minutes = "Weekly", oneWeek
			weekly = []Window{w}
		case kind == "TIME_LIMIT":
			w.Label, w.Minutes = "MCP (monthly)", oneMonth
			tools = []Window{w}
		default:
			w.Label = capitalize(kind)
			if kind == "TOKENS_LIMIT" {
				w.Label = fmt.Sprintf("Tokens (%d%s)", count, map[int]string{3: "h", 5: "mo", 6: "w"}[unit])
			} else if kind == "" {
				w.Label = "Quota"
			}
			others = append(others, w)
		}
	}
	return slices.Concat(fiveHour, weekly, tools, others)
}

func fetchOpenCodeGo(c *check) (Snapshot, error) {
	answer, err := c.get("https://opencode.ai/zen/go/v1/usage", map[string]string{"User-Agent": keyAgent})
	if err != nil {
		return Snapshot{}, err
	}
	switch {
	case strings.Contains(string(answer.body), "api_key_expired"), answer.status == 401:
		return Snapshot{}, refusedError{401}
	case answer.status == 403:
		return Snapshot{}, fmt.Errorf("This key has no active OpenCode Go subscription.")
	}
	usage := child(answer.object(), "usage")
	if usage == nil {
		return Snapshot{}, noAnswer("OpenCode Go")
	}
	return Snapshot{Windows: openCodeGoWindows(usage), Plan: Plan{Type: "opencode-go", Label: "OpenCode Go"}}, nil
}

func openCodeGoWindows(usage object) []Window {
	var out []Window
	for _, limit := range []struct {
		key, label string
		minutes    int
	}{{"rolling", "5-hour", fiveHours}, {"weekly", "Weekly", oneWeek}, {"monthly", "Monthly", oneMonth}} {
		entry := child(usage, limit.key)
		if entry == nil {
			continue
		}
		used, ok := number(entry, "percent")
		if strings.EqualFold(text(entry, "status"), "rate-limited") {
			used, ok = 100, true // the percentage can lag behind
		}
		out = append(out, percentWindow(limit.label, limit.minutes, when(text(entry, "resetsAt", "resets_at")), used, ok))
	}
	return out
}

func fetchExperientialLabs(c *check) (Snapshot, error) {
	var credits, key reply
	var errCredits error
	var both sync.WaitGroup
	both.Go(func() { credits, errCredits = c.get("https://api.experientiallabs.ai/api/v1/credits", nil) })
	both.Go(func() { key, _ = c.get("https://api.experientiallabs.ai/api/v1/key", nil) })
	both.Wait()
	if credits.status == 401 || key.status == 401 {
		return Snapshot{}, refusedError{401}
	}
	if errCredits != nil {
		return Snapshot{}, errCredits
	}
	balance := child(credits.object(), "data")
	if balance == nil {
		return Snapshot{}, noAnswer("Experiential Labs")
	}
	own := child(key.object(), "data")
	out := Snapshot{Windows: experientialLabsWindows(balance, own)}
	if flag(own, "is_free_tier") {
		out.Plan = Plan{Type: "free", Label: "Free tier"}
	}
	return out, nil
}

// experientialLabsWindows shows the balance first, then the key's own daily cap.
func experientialLabsWindows(credits, key object) []Window {
	var out []Window
	if total, ok := number(credits, "total_credits"); ok {
		used, okUsed := number(credits, "total_usage")
		w := amountWindow("Credits", unitUSD, used, total)
		if total <= 0 {
			w.UsedPercent = 100
		}
		w.Note, w.unreadable = spendNote(key), !okUsed
		out = append(out, w)
	}
	if limit := numberOr(key, 0, "limit"); limit > 0 {
		left, ok := number(key, "limit_remaining")
		if !ok {
			var today float64
			today, ok = number(key, "usage_daily")
			left = limit - today
		}
		w := amountWindow("Daily key limit", unitUSD, limit-max(0, left), limit)
		w.Minutes, w.unreadable = oneDay, !ok
		out = append(out, w)
	}
	return out
}

func spendNote(key object) string {
	var parts []string
	for _, period := range []struct{ field, name string }{
		{"usage_daily", "today"}, {"usage_weekly", "this week"}, {"usage_monthly", "this month"},
	} {
		if spent, ok := number(key, period.field); ok {
			amount := fmt.Sprintf("$%.2f", spent)
			if spent > 0 && spent < 0.01 {
				amount = "<$0.01"
			}
			parts = append(parts, amount+" "+period.name)
		}
	}
	if len(parts) == 0 {
		return ""
	}
	return "Spent " + strings.Join(parts, " · ")
}
