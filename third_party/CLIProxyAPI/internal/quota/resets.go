package quota

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	log "github.com/sirupsen/logrus"
)

// Using a saved limit reset. Only the owner starts this, never VibeRouter by itself, and a
// request that may have reached the provider is not sent twice. A port of the Mac app's
// RateLimitResetService.swift.

const resetTimeout = 60 * time.Second

// savedReset is one reset the provider keeps for the account. The id never leaves this package.
type savedReset struct {
	id      string
	expires time.Time // zero when it does not expire
}

func countResets(all []savedReset) *Resets {
	out := &Resets{Available: len(all), UsableNow: len(all) > 0}
	if first, ok := soonest(all); ok {
		out.NextExpiresAt = first.expires
	}
	return out
}

// soonest picks the reset that expires first, so that none is lost.
func soonest(all []savedReset) (savedReset, bool) {
	if len(all) == 0 {
		return savedReset{}, false
	}
	return slices.MinFunc(all, func(a, b savedReset) int {
		switch {
		case a.expires.Equal(b.expires):
			return 0
		case a.expires.IsZero():
			return 1
		case b.expires.IsZero():
			return -1
		}
		return a.expires.Compare(b.expires)
	}), true
}

// Why a reset was not used. The texts are for a person.
var (
	errResetsUnread  = errors.New("The saved resets could not be read, so nothing was used. Try again later.")
	errNoReset       = errors.New("There is no saved reset to use.")
	errResetRefused  = errors.New("The provider did not use the reset. Try again later.")
	errResetUnclear  = errors.New("The provider did not confirm the reset. Look at the limits before you try again: it may have been used.")
	errNoResetsHere  = errors.New("This provider has no saved resets.")
	errResetSignedIn = errors.New("The provider refused this sign-in, so nothing was used. Sign in again.")
)

var resetUsers = map[string]func(*check) (string, error){"codex": useCodexReset, "claude": useClaudeReset, "xai": useGrokReset}

// UseReset uses one saved reset of an account and says what came of it.
func (s *Service) UseReset(index string) (string, error) {
	account, ok := s.accountAt(index)
	if !ok {
		return "", ErrNoAccount
	}
	use := resetUsers[account.Reader]
	if use == nil {
		return "", errNoResetsHere
	}
	st, err := s.begin(account)
	if err != nil {
		return "", err
	}
	// Not cut off by a shutdown: whether the reset was used would stay unknown.
	ctx, cancel := context.WithTimeout(context.Background(), resetTimeout)
	defer cancel()
	c := s.action(ctx, account)
	defer c.client.CloseIdleConnections()
	var message string
	err = s.withToken(c, false, func() (errUse error) {
		message, errUse = use(c)
		return errUse
	})
	var refused refusedError
	switch {
	case errors.Is(err, ErrSignInEnded), errors.As(err, &refused):
		err = errResetSignedIn
	case errors.Is(err, errUnreachable), errors.Is(err, errSlowDown):
		err = errResetsUnread
	}
	s.mu.Lock()
	st.forget = true
	if err == nil {
		st.StartedAt, st.StartNotAgain = time.Time{}, time.Time{} // the 5-hour limit is empty again
	}
	s.mu.Unlock()
	s.end(account, st, err == nil || errors.Is(err, errResetUnclear))
	if err != nil {
		log.Infof("a saved reset of a %s account was not used: %v", account.Provider, err)
		return "", err
	}
	log.Infof("used a saved reset of a %s account", account.Provider)
	return message, nil
}

// submit sends the request that uses the reset.
func (c *check) submit(address string, body []byte, headers map[string]string) (reply, error) {
	answer, err := c.do(http.MethodPost, address, body, headers)
	switch {
	case err != nil || answer.status >= 500:
		return reply{}, errResetUnclear
	case answer.refused():
		return reply{}, refusedError{answer.status}
	case !answer.ok():
		return reply{}, errResetRefused
	}
	return answer, nil
}

func withJSON(headers map[string]string) map[string]string {
	out := map[string]string{"Content-Type": "application/json"}
	for name, value := range headers {
		out[name] = value
	}
	return out
}

func useCodexReset(c *check) (string, error) {
	workspace, _ := codexSeat(c)
	headers := codexResetHeaders(workspace)
	list, err := c.get(chatGPT+"/wham/rate-limit-reset-credits", headers)
	if err != nil {
		return "", err
	}
	if list.refused() {
		return "", refusedError{list.status}
	}
	inventory := list.object()
	if inventory == nil {
		return "", errResetsUnread
	}
	credit, ok := soonest(filter(codexResetCredits(inventory, c.now), func(r savedReset) bool { return r.id != "" }))
	if !ok {
		return "", errNoReset
	}
	body, err := json.Marshal(object{"credit_id": credit.id, "redeem_request_id": uuid.NewString()})
	if err != nil {
		return "", err
	}
	answer, err := c.submit(chatGPT+"/wham/rate-limit-reset-credits/consume", body, withJSON(headers))
	if err != nil {
		return "", err
	}
	result := answer.object()
	if code := strings.ToLower(text(result, "code")); code != "" && code != "reset" && code != "ok" {
		return "", errResetRefused
	}
	if cleared := int(numberOr(result, 0, "windows_reset")); cleared > 1 {
		return fmt.Sprintf("Reset used. %d limits are empty again.", cleared), nil
	}
	return "Reset used. The limit is empty again.", nil
}

func useGrokReset(c *check) (string, error) {
	list, err := c.send(http.MethodPost, grokBilling+"GetRemainingResets", emptyMessage, grokHeaders)
	if err != nil {
		return "", err
	}
	if status := grpcStatus(list); list.refused() || status == 16 || status == 7 {
		return "", refusedError{http.StatusUnauthorized}
	} else if !list.ok() || status != 0 {
		return "", errResetsUnread
	}
	token, ok := soonest(grokResets(list.body, c.now))
	if !ok {
		return "", errNoReset
	}
	answer, err := c.submit(grokBilling+"RedeemReset", grokRedeem(token.id), grokHeaders)
	if err != nil {
		return "", err
	}
	switch grpcStatus(answer) {
	case 0:
		return "Reset used. The weekly limit is empty again.", nil
	case 7, 16:
		return "", refusedError{http.StatusUnauthorized}
	}
	return "", errResetRefused
}

// grokRedeem is a gRPC-web frame around the id at field 10.
func grokRedeem(id string) []byte {
	message := append(binary.AppendUvarint([]byte{10<<3 | 2}, uint64(len(id))), id...)
	return append(binary.BigEndian.AppendUint32([]byte{0}, uint32(len(message))), message...)
}

// Claude's two programs: a grant that is saved for later, and Claude Code's own reset of the
// 5-hour limit.
const (
	claudeSavedGrant   = "cedar_ember"
	claudeSessionReset = "juniper_tide"
)

var claudeGrantID = regexp.MustCompile(`^[a-z0-9_-]{1,40}$`)

func useClaudeReset(c *check) (string, error) {
	profile, err := c.get(claudeAPI+"/profile", claudeResetHeaders)
	if err != nil {
		return "", err
	}
	if profile.refused() {
		return "", refusedError{profile.status}
	}
	organization := text(child(profile.object(), "organization"), "uuid", "id", "organization_uuid")
	inventory := readClaudeInventory(c)
	switch {
	case inventory == nil || organization == "":
		return "", errResetsUnread
	case inventory.webOnly && !inventory.usable:
		return "", errors.New("This reset can only be used on claude.ai, under Settings, Usage. Nothing was used.")
	case !inventory.usable && inventory.available > 0:
		return "", errors.New("Claude only accepts this reset once you reach a limit. Nothing was used.")
	case !inventory.usable:
		return "", errNoReset
	}
	request := object{"program": inventory.program}
	if inventory.program == claudeSavedGrant {
		if !claudeGrantID.MatchString(inventory.grant) {
			return "", errResetRefused
		}
		request["grant_id"], request["request_id"] = inventory.grant, uuid.NewString()
	}
	body, err := json.Marshal(request)
	if err != nil {
		return "", err
	}
	answer, err := c.submit("https://api.anthropic.com/api/organizations/"+url.PathEscape(organization)+"/reset_rate_limits", body, withJSON(claudeResetHeaders))
	if err != nil {
		return "", err
	}
	switch text(answer.object(), "result") {
	case "reset":
		if inventory.program == claudeSessionReset {
			return "Reset used. The 5-hour limit is empty again. The weekly limit still applies.", nil
		}
		return "Reset used. The limit is empty again.", nil
	case "not_limited":
		return "", errors.New("Claude did not use the reset, because this account is not at a limit.")
	case "already_used":
		return "", errors.New("This reset was already used. Nothing changed.")
	case "cooldown", "rate_limited":
		return "", errors.New("Claude is not ready for another reset. Nothing was used. Try again in a minute.")
	case "ineligible":
		return "", errors.New("This reset is not available anymore. Nothing was used.")
	case "auth_error":
		return "", errResetSignedIn
	}
	return "", errResetUnclear
}
