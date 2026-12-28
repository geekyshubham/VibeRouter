package quota

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	kiroauth "github.com/router-for-me/CLIProxyAPI/v7/internal/auth/kiro"
)

func fetchKiro(c *check) (Snapshot, error) {
	limits, err := kiroLimits(c)
	if err != nil {
		return Snapshot{}, err
	}
	return parseKiro(limits, c.now), nil
}

func kiroLimits(c *check) (object, error) {
	region, err := kiroauth.Region(c.account.Metadata)
	if err != nil {
		return nil, refusedError{http.StatusUnauthorized}
	}
	body := object{"origin": "KIRO_CLI", "isEmailRequired": true}
	query := url.Values{"origin": {"KIRO_CLI"}, "isEmailRequired": {"true"}}
	if arn := kiroauth.Value(c.account.Metadata, "profile_arn", "profileArn"); arn != "" {
		body["profileArn"] = arn
		query.Set("profileArn", arn)
	}
	data, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	answer, err := c.send(http.MethodPost, "https://codewhisperer."+region+".amazonaws.com/?"+query.Encode(), data, map[string]string{
		"Content-Type": "application/x-amz-json-1.0", "X-Amz-Target": "AmazonCodeWhispererService.GetUsageLimits",
	})
	if err != nil {
		return nil, err
	}
	if answer.refused() {
		return nil, refusedError{answer.status}
	}
	limits := answer.object()
	if limits == nil {
		return nil, noAnswer("Kiro")
	}
	return limits, nil
}

// KiroIdentity is who a Kiro sign-in belongs to. Kiro's sign-in itself does not say.
type KiroIdentity struct{ UserID, Email string }

// ReadKiroIdentity asks Kiro whose sign-in a new record is.
func ReadKiroIdentity(ctx context.Context, transport http.RoundTripper, record map[string]any) (KiroIdentity, error) {
	limits, err := kiroLimits(&check{
		ctx: ctx, client: newHTTPClient(transport), account: Account{Metadata: record},
		token: kiroauth.Value(record, "access_token", "accessToken"),
	})
	if err != nil {
		return KiroIdentity{}, err
	}
	return kiroIdentity(limits), nil
}

func kiroIdentity(limits object) KiroIdentity {
	user := child(limits, "userInfo")
	if user == nil {
		user = child(limits, "user_info")
	}
	out := KiroIdentity{UserID: text(user, "userId", "userID"), Email: text(user, "email", "emailAddress", "email_address")}
	if !strings.Contains(out.Email, "@") {
		out.Email = ""
	}
	return out
}

// kiroPlanName writes "KIRO PRO+" the way kiro.dev does: "Kiro Pro+".
func kiroPlanName(reported string) string {
	if !strings.HasPrefix(reported, "KIRO ") {
		return reported
	}
	return capitalize(reported)
}

func parseKiro(limits object, now time.Time) Snapshot {
	reported := kiroPlanName(text(child(limits, "subscriptionInfo"), "subscriptionTitle", "type"))
	breakdown := children(limits, "usageBreakdownList")
	var credit object
	for _, entry := range breakdown {
		if credit == nil || (text(entry, "resourceType") == "CREDIT" && text(credit, "resourceType") != "CREDIT") {
			credit = entry
		}
	}
	used, okUsed := number(credit, "currentUsageWithPrecision", "currentUsage")
	plan, okPlan := number(credit, "usageLimitWithPrecision", "usageLimit")
	overage := numberOr(credit, 0, "currentOveragesWithPrecision", "currentOverages")

	out := Snapshot{Plan: Plan{Type: reported, Label: reported}}
	if reported != "" && (overage > 0 || (plan > 0 && used > plan)) {
		out.Plan.Label += " + overage"
	}
	switch {
	case credit == nil:
	case !okUsed || !okPlan:
		out.Windows = []Window{{Label: "Credits", unreadable: true}}
	default:
		config := child(credit, "overageConfiguration")
		if config == nil {
			config = child(limits, "overageConfiguration")
		}
		charges, ok := number(credit, "overageCharges")
		if !ok {
			charges = numberOr(limits, 0, "overageCharges")
		}
		resets := epoch(numberOr(credit, numberOr(limits, 0, "nextDateReset"), "nextDateReset"))
		out.Windows = kiroCredits(used, plan, overage, numberOr(credit, 0, "overageCapWithPrecision", "overageCap"),
			text(config, "overageStatus", "status"), charges, reported)
		for i := range out.Windows {
			out.Windows[i].Minutes, out.Windows[i].ResetsAt = oneMonth, resets
		}
	}
	for _, entry := range breakdown {
		if bonus, ok := kiroBonus(entry, now); ok {
			out.Windows = append(out.Windows, bonus)
		}
	}
	return out
}

// kiroCredits works out what the credits are counted against. The reported use already contains
// the overage. The included credits of a Free plan are not shown alone: they are gone as soon
// as real use starts, and the account would read as used up.
func kiroCredits(used, plan, overage, overageCap float64, status string, charges float64, name string) []Window {
	used, plan, overage, overageCap = max(0, used), max(0, plan), max(0, overage), max(0, overageCap)
	enabled := status == "" || strings.EqualFold(status, "ENABLED")
	// Free is 50 included under an overage cap of 10,000. Power's plan already is that 10,000,
	// so adding the cap again would show 20,000.
	small := enabled && plan > 0 && overageCap > plan
	ceiling := max(plan, overageCap)
	if small {
		ceiling = plan + overageCap
	} else if !enabled && plan > 0 {
		ceiling = plan
	}
	if ceiling <= 0 && used <= 0 {
		return nil
	}
	label := "Credits"
	if name != "" {
		label = name + " credits"
	}
	credits := amountWindow(label, unitCredits, used, max(ceiling, used))
	credits.ID = "credits"
	out := []Window{credits}
	if overage > 0 || small {
		var notes []string
		if charges > 0 {
			notes = append(notes, fmt.Sprintf("$%.2f billed", charges))
		}
		total := max(overageCap, overage)
		if !enabled {
			notes = append(notes, "overage now disabled")
			total = overage
		}
		extra := amountWindow("Overage", unitCredits, overage, total)
		extra.Note = strings.Join(notes, ", ")
		out = append(out, extra)
	}
	return out
}

func kiroBonus(entry object, now time.Time) (Window, bool) {
	trial := child(entry, "freeTrialInfo")
	limit := numberOr(trial, 0, "usageLimitWithPrecision", "usageLimit")
	if limit <= 0 {
		return Window{}, false
	}
	used, ok := number(trial, "currentUsageWithPrecision", "currentUsage")
	if !ok {
		return Window{Label: "Bonus credits", unreadable: true}, true
	}
	w := amountWindow("Bonus", unitCredits, max(0, used), max(limit, used))
	if at, ok := number(trial, "freeTrialExpiry", "expiryDate"); ok {
		w.ResetsAt = epoch(at)
	} else if days, ok := number(trial, "daysRemaining"); ok {
		w.ResetsAt = now.Add(time.Duration(days * 24 * float64(time.Hour))).UTC()
	}
	return w, true
}
