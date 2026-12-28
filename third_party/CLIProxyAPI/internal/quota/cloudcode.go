package quota

import (
	"encoding/json"
	"slices"
	"strings"
	"sync"
	"time"
)

// The host the Antigravity app reads. The production host often reports untouched limits while
// this one shows the real use, so it is not a fallback: a failed check keeps the last limits.
const cloudCode = "https://daily-cloudcode-pa.googleapis.com/v1internal:"

const (
	antigravityAgent    = "antigravity/1.20.5 darwin/arm64"
	antigravityCLIAgent = "antigravity/cli/1.4.3 darwin/arm64"
)

func fetchCloudCode(c *check) (Snapshot, error) {
	antigravity := c.account.Provider == "antigravity"
	// A Gemini sign-in for several projects lists them all. They share one allowance.
	project, _, _ := strings.Cut(text(c.account.Metadata, "project_id"), ",")
	project = strings.TrimSpace(project)

	body, assistBody := object{}, object{"mode": "FULL_ELIGIBILITY_CHECK", "metadata": object{
		"ideName": "gemini-cli", "ideType": "IDE_UNSPECIFIED", "platform": "DARWIN_ARM64", "pluginType": "GEMINI", "updateChannel": "stable",
	}}
	summaryAgent := antigravityAgent
	if antigravity {
		assistBody["metadata"].(object)["ideName"] = "antigravity"
		assistBody["metadata"].(object)["ideType"] = "ANTIGRAVITY"
		summaryAgent = antigravityCLIAgent // only this one is told about the separate Argon pool
	}
	if project != "" {
		body["project"] = project
		assistBody["cloudaicompanionProject"] = project
	}

	type result struct {
		reply reply
		err   error
	}
	var summary, detail, assist result
	var all sync.WaitGroup
	ask := func(into *result, method, agent string, body object) {
		all.Go(func() {
			data, err := json.Marshal(body)
			if err != nil {
				into.err = err
				return
			}
			into.reply, into.err = c.send("POST", cloudCode+method, data, map[string]string{
				"Content-Type": "application/json", "User-Agent": agent, "X-Goog-Api-Client": "gl-node/22.21.1",
			})
		})
	}
	ask(&summary, "retrieveUserQuotaSummary", summaryAgent, body)
	ask(&detail, "retrieveUserQuota", antigravityAgent, body)
	ask(&assist, "loadCodeAssist", antigravityAgent, assistBody)
	all.Wait()

	if summary.reply.status == 401 || detail.reply.status == 401 {
		return Snapshot{}, refusedError{401}
	}
	out := Snapshot{Plan: cloudCodePlan(assist.reply.object())}
	if pools := summary.reply.object(); pools != nil {
		out.Groups = cloudCodeGroups(pools)
		// The summary often lists only Claude and GPT. Gemini's weekly limit is then in the
		// limits per model, and it is the one that stands for the account.
		if !slices.ContainsFunc(out.Groups, func(g Group) bool { return (Window{Label: g.Title}).isGoogle() }) {
			if google, ok := googleWeekly(detail.reply.object()); ok {
				out.Groups = append([]Group{google}, out.Groups...)
			}
		}
		if len(out.Groups) > 0 {
			return out, nil
		}
	}
	if models := detail.reply.object(); models != nil {
		out.Windows = cloudCodeModels(models)
		return out, nil
	}
	for _, err := range []error{summary.err, detail.err} {
		if err != nil {
			return Snapshot{}, err
		}
	}
	return Snapshot{}, noAnswer(Label(c.account.Provider))
}

// cloudCodePlan prefers the paid tier: Pro seats report a free current tier beside it.
func cloudCodePlan(assist object) Plan {
	paid, current := child(assist, "paidTier"), child(assist, "currentTier")
	id, name := text(current, "id"), text(paid, "name", "displayName")
	paidID := text(paid, "id")
	if id == "" || (paidID != "" && !strings.EqualFold(paidID, "free-tier")) {
		id = paidID
	}
	if name == "" {
		name = text(current, "name", "displayName")
	}
	label := cloudCodeTier(id, name)
	credits := children(paid, "availableCredits")
	if credits == nil {
		credits = children(current, "availableCredits")
	}
	if slices.ContainsFunc(credits, func(row object) bool {
		return strings.Contains(strings.ToUpper(text(row, "creditType")), "GOOGLE_ONE")
	}) && !strings.Contains(strings.ToLower(label), "credit") {
		label = strings.TrimPrefix(label+" · One AI credits", " · ")
	}
	return Plan{Type: id, Label: label}
}

func cloudCodeTier(id, name string) string {
	if strings.Contains(strings.ToLower(name), "starter quota") {
		return "Starter"
	}
	if name != "" {
		return name
	}
	for _, tier := range []struct{ word, label string }{
		{"ultra", "Ultra"}, {"pro", "Google AI Pro"}, {"standard", "Standard"}, {"free", "Free"},
	} {
		if strings.Contains(strings.ToLower(id), tier.word) {
			return tier.label
		}
	}
	return id
}

// cloudCodeUsed reads how much of a bucket is used. Google sends what remains, as a fraction or
// now and then as a percentage. It reports false when the value is missing: neither full nor empty.
func cloudCodeUsed(bucket object) (float64, bool) {
	if flag(bucket, "isExhausted") {
		return 100, true
	}
	left, ok := number(bucket, "remainingFraction")
	if !ok {
		return 0, false
	}
	if left > 1.5 { // cannot be a fraction
		return clamp(100 - left), true
	}
	return clamp((1 - left) * 100), true
}

// unavailable marks models the account cannot use: they "reset" in 1970.
func unavailable(bucket object) bool { return strings.HasPrefix(text(bucket, "resetTime"), "1970-") }

func cloudCodeGroups(summary object) []Group {
	var out []Group
	for _, group := range children(summary, "groups") {
		title := text(group, "displayName", "name")
		if title == "" {
			title = "Model group"
		}
		var windows []Window
		for _, bucket := range children(group, "buckets") {
			if !unavailable(bucket) {
				windows = append(windows, cloudCodeBucket(bucket, title))
			}
		}
		if timed := filter(windows, func(w Window) bool { return w.Minutes > 0 }); len(timed) > 0 {
			windows = timed
		}
		if len(windows) == 0 {
			continue
		}
		slices.SortStableFunc(windows, func(a, b Window) int {
			if a.Minutes == b.Minutes {
				return strings.Compare(a.Label, b.Label)
			}
			if a.Minutes == 0 || b.Minutes == 0 {
				return b.Minutes - a.Minutes
			}
			return a.Minutes - b.Minutes
		})
		subtitle := text(group, "description")
		if first, _, more := strings.Cut(subtitle, ". "); more {
			subtitle = first + "."
		}
		out = append(out, Group{ID: slug(title), Title: title, Subtitle: subtitle, Windows: windows})
	}
	return out
}

func cloudCodeBucket(bucket object, group string) Window {
	name := text(bucket, "displayName")
	if cut := len(name) - len(" Remaining"); cut >= 0 && strings.EqualFold(name[cut:], " Remaining") {
		name = name[:cut] // the number shown is what was used
	}
	if name == "" || strings.EqualFold(name, "remaining") {
		name = "Limit"
	}
	if prefix := group + " "; len(name) > len(prefix) && strings.EqualFold(name[:len(prefix)], prefix) {
		name = name[len(prefix):]
	}
	minutes := 0
	hint := strings.ToLower(text(bucket, "bucketId", "id") + " " + text(bucket, "window") + " " + name)
	switch {
	case strings.Contains(hint, "5h") || strings.Contains(hint, "five"):
		minutes = fiveHours
	case strings.Contains(hint, "week"):
		minutes = oneWeek
	case strings.Contains(hint, "day") || strings.Contains(hint, "daily"):
		minutes = oneDay
	}
	used, ok := cloudCodeUsed(bucket)
	w := percentWindow(shortPool(group)+" · "+name, minutes, when(text(bucket, "resetTime")), used, ok)
	w.Note = text(bucket, "description")
	return w
}

func shortPool(title string) string {
	lower := strings.ToLower(title)
	switch {
	case strings.Contains(lower, "claude") || strings.Contains(lower, "gpt") || strings.Contains(lower, "3p"):
		return "Claude/GPT"
	case strings.Contains(lower, "argon"):
		return "Argon"
	case strings.Contains(lower, "gemini"):
		return "Gemini"
	}
	return title
}

// googleWeekly is Gemini's shared limit, taken from the limits per model. All of its models
// reset together, so the fullest one stands for them.
func googleWeekly(detail object) (Group, bool) {
	const label = "Gemini · Weekly"
	worst, found := percentWindow(label, oneWeek, time.Time{}, 0, false), false
	for _, bucket := range children(detail, "buckets") {
		if !strings.Contains(strings.ToLower(text(bucket, "modelId", "model_id", "name")), "gemini") || unavailable(bucket) {
			continue
		}
		found = true
		if used, ok := cloudCodeUsed(bucket); ok && (worst.unreadable || used > worst.UsedPercent) {
			worst = percentWindow(label, oneWeek, when(text(bucket, "resetTime")), used, true)
		}
	}
	return Group{ID: "gemini_models", Title: "Gemini Models", Subtitle: "Google", Windows: []Window{worst}}, found
}

// cloudCodeModels shows the fullest limit of each model family.
func cloudCodeModels(detail object) []Window {
	best := map[string]Window{}
	add := func(model string, bucket object) {
		if bucket == nil || unavailable(bucket) {
			return
		}
		family := modelFamily(model)
		used, ok := cloudCodeUsed(bucket)
		if old, seen := best[family]; !seen || (ok && (old.unreadable || used > old.UsedPercent)) {
			best[family] = percentWindow(family, 0, when(text(bucket, "resetTime")), used, ok)
		}
	}
	for _, bucket := range children(detail, "buckets") {
		if model := text(bucket, "modelId", "model_id", "name"); model != "" {
			add(model, bucket)
		}
	}
	if len(best) == 0 {
		for _, model := range children(detail, "models") {
			info := child(model, "quotaInfo")
			if info == nil {
				info = child(model, "quota")
			}
			add(text(model, "name", "modelId", "model", "displayName"), info)
		}
	}
	families := make([]string, 0, len(best))
	for family := range best {
		families = append(families, family)
	}
	order := []string{"Claude Opus", "Claude Sonnet", "Claude", "GPT-OSS", "Gemini Pro", "Gemini Flash", "Gemini"}
	place := func(family string) int {
		if i := slices.Index(order, family); i >= 0 {
			return i
		}
		return len(order)
	}
	slices.SortFunc(families, func(a, b string) int {
		if place(a) != place(b) {
			return place(a) - place(b)
		}
		return strings.Compare(a, b)
	})
	var out []Window
	for _, family := range families {
		out = append(out, best[family])
	}
	return out
}

func modelFamily(model string) string {
	id := strings.ToLower(model)
	has := func(word string) bool { return strings.Contains(id, word) }
	switch {
	case has("opus"):
		return "Claude Opus"
	case has("sonnet"):
		return "Claude Sonnet"
	case has("claude") || has("anthropic"):
		return "Claude"
	case has("gpt") || strings.HasPrefix(id, "chat_"):
		return "GPT-OSS"
	case has("flash") || strings.HasPrefix(id, "tab_"):
		return "Gemini Flash"
	case has("pro"):
		return "Gemini Pro"
	case has("gemini") || has("gemma"):
		return "Gemini"
	case id == "":
		return "Model"
	}
	return capitalize(strings.TrimPrefix(model, "models/"))
}
