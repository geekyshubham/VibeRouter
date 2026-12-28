package quota

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	log "github.com/sirupsen/logrus"
)

// Starting a 5-hour limit. It begins to count with the first request, so one very short request
// starts it before the owner needs it. A port of the Mac app's QuotaWakeService.swift and
// QuotaWakeScheduler.swift for Codex only. Claude refuses such a request (429), and Antigravity
// answers it but does not count it: the reset time keeps moving (both tried in December 2026).

const (
	shortLimit    = 6 * 60 // minutes; no longer limit is started
	startSlack    = 2 * time.Minute
	startTimeout  = 90 * time.Second
	startRetry    = 10 * time.Minute // after the provider could not be reached
	startRetryMax = time.Hour        // after it refused
	startProof    = 3 * time.Minute  // by then a check shows whether it counts
	startPrompt   = "Reply with the single word OK."
)

// StartRecord is the last time a 5-hour limit was started, or could not be.
type StartRecord struct {
	At      time.Time `json:"at"`
	OK      bool      `json:"ok"`
	Auto    bool      `json:"auto"`
	Message string    `json:"message"`
}

// StartReport is what the console shows about starting an account's 5-hour limit.
type StartReport struct {
	CanStart bool         `json:"can_start"`
	AutoAt   *time.Time   `json:"auto_at"` // when it is started by itself; null when that is off
	Last     *StartRecord `json:"last"`
}

// Errors of StartLimit and UseReset. Their texts are for a person.
var (
	ErrNoAccount  = errors.New("there is no such account")
	errAccountOff = errors.New("This account is off. Turn it on first.")
	errActing     = errors.New("VibeRouter is still working on this account. Try again in a moment.")
	errCannot     = errors.New("This account has no 5-hour limit that can be started.")
	errNotNow     = errors.New("The 5-hour limit cannot be started now. It is already counting, or a longer limit is used up.")
	errStopping   = errors.New("VibeRouter is stopping. Try again in a moment.")
)

type limitedError struct{ resetsIn time.Duration }

func (e limitedError) Error() string { return "the account is at its limit" }

var (
	errOtherModel  = errors.New("the account cannot use this model")
	errNotAccepted = errors.New("the provider did not accept the request")
)

// startWindow finds the 5-hour limit a start would begin, and whether a longer limit that is
// used up would refuse it.
func startWindow(account Account, snapshot Snapshot, now time.Time) (short Window, blocked, ok bool) {
	if account.Reader != "codex" {
		return Window{}, false, false
	}
	for _, w := range snapshot.Windows {
		switch {
		case strings.Contains(w.Label, " · ") || w.Label == "Code review": // covers something else
		case w.Minutes > 0 && w.Minutes <= shortLimit:
			if !ok {
				short, ok = w, true
			}
		case w.used(now) >= 100:
			blocked = true
		}
	}
	return short, blocked, ok
}

// countsUntil is when the 5-hour limit that counts now resets, or zero when none counts. An
// unused limit that has not started is reported as resetting a full 5 hours after the check.
func (st *accountState) countsUntil(w Window, now time.Time) time.Time {
	if w.ResetsAt.After(now) && w.counts(st.Last.At) {
		return w.ResetsAt
	}
	length := time.Duration(w.Minutes) * time.Minute
	if own := st.StartedAt.Add(length); !st.StartedAt.IsZero() && own.After(now) {
		return own // until a check says otherwise
	}
	return time.Time{}
}

// counts reports whether a limit read at a time was counting then.
func (w Window) counts(at time.Time) bool {
	return w.UsedPercent > 0 || (!w.ResetsAt.IsZero() && w.ResetsAt.Before(at.Add(time.Duration(w.Minutes)*time.Minute-startSlack)))
}

// proveStart takes back a start that the provider answered but did not count. The caller holds mu.
func (st *accountState) proveStart(account Account) {
	if st.StartedAt.IsZero() || st.LastStart == nil || !st.LastStart.OK || st.Last.At.Sub(st.StartedAt) < startProof {
		return
	}
	w, _, ok := startWindow(account, *st.Last, st.Last.At)
	length := time.Duration(w.Minutes) * time.Minute
	if !ok || w.counts(st.Last.At) || st.Last.At.After(st.StartedAt.Add(length-startSlack)) {
		return
	}
	st.StartNotAgain, st.StartedAt = st.StartedAt.Add(length), time.Time{}
	record := *st.LastStart
	record.OK, record.Message = false, Label(account.Provider)+" answered, but the 5 hours did not start counting."
	st.LastStart = &record
}

// autoStartAt is when the limit is started by itself. The caller holds mu.
func (s *Service) autoStartAt(account Account, st *accountState, w Window, now time.Time) (time.Time, bool) {
	if !s.opt.Background || s.opt.AutoStart == nil {
		return time.Time{}, false
	}
	on, wait := s.opt.AutoStart(account.Provider)
	if !on {
		return time.Time{}, false
	}
	at := now
	if until := st.countsUntil(w, now); !until.IsZero() {
		at = until.Add(wait)
	} else if w.hasReset(now) {
		at = w.ResetsAt.Add(wait)
	}
	if at.Before(st.StartNotAgain) {
		at = st.StartNotAgain
	}
	return at, true
}

func (s *Service) startReport(account Account, st *accountState, now time.Time) *StartReport {
	snapshot := st.shown()
	if snapshot == nil {
		return nil
	}
	short, blocked, ok := startWindow(account, *snapshot, now)
	if !ok {
		return nil
	}
	out := &StartReport{CanStart: !blocked && !st.acting && st.countsUntil(short, now).IsZero(), Last: st.LastStart}
	if at, on := s.autoStartAt(account, st, short, now); on && !blocked {
		out.AutoAt = moment(at)
	}
	return out
}

// startDue starts the limits whose time has come. It needs current numbers: without them it
// could send a request to an account that is at its limit or signed out.
func (s *Service) startDue() {
	now := s.opt.Now()
	for _, account := range s.opt.Accounts() {
		s.mu.Lock()
		st := s.current(account)
		due := false
		if st != nil && !account.Off && !st.pending && st.State == stateOK && st.Last != nil {
			if short, blocked, ok := startWindow(account, *st.Last, now); ok && !blocked {
				at, on := s.autoStartAt(account, st, short, now)
				due = on && !now.Before(at)
			}
		}
		s.mu.Unlock()
		if !due {
			continue
		}
		if st, err := s.begin(account); err == nil {
			go func() { _, _ = s.sendStart(account, st, true) }()
		}
	}
}

// begin marks an account as busy until end, so that two clicks do not become two requests.
func (s *Service) begin(account Account) (*accountState, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	st := s.stateOf(account)
	switch {
	case s.ctx.Err() != nil:
		return nil, errStopping
	case account.Off:
		return nil, errAccountOff
	case st.acting:
		return nil, errActing
	}
	st.acting = true
	s.checks.Add(1)
	return st, nil
}

// end saves what an action left behind. After one that worked the limits are read again.
func (s *Service) end(account Account, st *accountState, readAgain bool) {
	s.mu.Lock()
	st.acting = false
	s.unsaved = true
	if readAgain && st.SlowDowns == 0 {
		st.Tried, st.NotBefore = time.Time{}, time.Time{}
	}
	s.mu.Unlock()
	if readAgain {
		s.Refresh(account.Index)
	}
	s.poke()
	s.checks.Done()
}

func (s *Service) accountAt(index string) (Account, bool) {
	for _, account := range s.opt.Accounts() {
		if account.Index == index {
			return account, true
		}
	}
	return Account{}, false
}

// action prepares requests on behalf of the owner, outside the checks.
func (s *Service) action(ctx context.Context, account Account) *check {
	client := newHTTPClient(s.opt.Transport(account.ID))
	client.Timeout = 0 // ctx has the deadline
	return &check{ctx: ctx, account: account, now: s.opt.Now(), client: client}
}

// StartLimit starts an account's 5-hour limit now and says what came of it.
func (s *Service) StartLimit(index string) (string, error) {
	account, ok := s.accountAt(index)
	if !ok {
		return "", ErrNoAccount
	}
	if startRequests[account.Reader] == nil {
		return "", errCannot
	}
	s.mu.Lock()
	var known *StartReport
	if st := s.current(account); st != nil && !st.acting {
		known = s.startReport(account, st, s.opt.Now())
	}
	s.mu.Unlock()
	if known != nil && !known.CanStart {
		return "", errNotNow
	}
	st, err := s.begin(account)
	if err != nil {
		return "", err
	}
	return s.sendStart(account, st, false)
}

// sendStart sends the request. begin was called for the account.
func (s *Service) sendStart(account Account, st *accountState, auto bool) (string, error) {
	ctx, cancel := context.WithTimeout(s.ctx, startTimeout)
	defer cancel()
	c := s.action(ctx, account)
	defer c.client.CloseIdleConnections()
	err := s.withToken(c, false, c.start)

	now, name := s.opt.Now(), Label(account.Provider)
	message, again := fmt.Sprintf("%s answered, so the 5-hour limit is counting now.", name), startRetryMax
	var limited limitedError
	var refused refusedError
	switch {
	case err == nil:
	case errors.As(err, &limited):
		message = name + " refused the request for now (429). Try again later." // not always a limit
		if limited.resetsIn > 0 {
			message = name + " did not start the limit: this account is at a limit that resets in about " + roughly(limited.resetsIn) + "."
			again = max(startRetry, limited.resetsIn)
		}
	case errors.Is(err, ErrSignInEnded), errors.As(err, &refused) && refused.status == http.StatusUnauthorized:
		message = "This sign-in has ended. Sign in again."
	case errors.As(err, &refused):
		message = name + " refused the request for this account."
	case errors.Is(err, errUnreachable):
		message, again = name+" could not be reached. Try again later.", startRetry
	default:
		message = name + " did not accept the request. Try again later."
	}
	s.mu.Lock()
	if s.ctx.Err() == nil { // a shutdown says nothing about the account
		st.LastStart = &StartRecord{At: now.UTC().Truncate(time.Second), OK: err == nil, Auto: auto, Message: message}
		if err == nil {
			st.StartedAt, st.StartNotAgain = now, time.Time{}
		} else {
			st.StartNotAgain = now.Add(again)
		}
	}
	s.mu.Unlock()
	s.end(account, st, err == nil)
	if err != nil {
		log.Infof("the 5-hour limit of a %s account was not started: %v", account.Provider, err)
		return "", errors.New(message)
	}
	log.Infof("started the 5-hour limit of a %s account (by itself: %v)", account.Provider, auto)
	return message, nil
}

func roughly(d time.Duration) string {
	minutes := max(1, int((d+time.Minute-1)/time.Minute))
	switch hours := (minutes + 30) / 60; {
	case minutes < 60:
		return fmt.Sprintf("%d min", minutes)
	case hours < 48:
		return fmt.Sprintf("%d h", hours)
	default:
		return fmt.Sprintf("%d days", (hours+12)/24)
	}
}

type startRequest struct {
	address string
	headers map[string]string
	body    object
}

// startRequests lists what to send: one request per model, the cheapest first.
var startRequests = map[string]func(*check) []startRequest{"codex": codexStart}

func codexStart(c *check) (out []startRequest) {
	workspace, _ := codexSeat(c)
	headers := map[string]string{
		"Content-Type": "application/json", "Accept": "text/event-stream", "User-Agent": "codex_cli_rs", "originator": "codex_cli_rs",
	}
	if workspace != "" {
		headers["ChatGPT-Account-Id"] = workspace
	}
	for _, model := range []string{"gpt-6-luna", "gpt-5.6-luna", "gpt-5.5"} {
		out = append(out, startRequest{chatGPT + "/codex/responses", headers, object{
			"model": model, "instructions": "", "store": false, "stream": true, // anything else is refused
			"input": []object{{"type": "message", "role": "user", "content": []object{{"type": "input_text", "text": startPrompt}}}},
		}})
	}
	return out
}

// start tries the models until one answers. Another model does not help an account that is at
// its limit or signed out, or a provider that is down.
func (c *check) start() error {
	err := errNotAccepted
	for _, request := range startRequests[c.account.Reader](c) {
		if err = c.startWith(request); !errors.Is(err, errOtherModel) {
			return err
		}
	}
	return err
}

func (c *check) startWith(request startRequest) error {
	body, err := json.Marshal(request.body)
	if err != nil {
		return err
	}
	answer, err := c.do(http.MethodPost, request.address, body, request.headers)
	if err != nil {
		return err
	}
	switch {
	case answer.ok():
		return streamFailure(answer.body)
	case answer.status == http.StatusTooManyRequests:
		var said object
		_ = json.Unmarshal(answer.body, &said)
		return limitedError{max(resetsIn(said), retryDelay(answer.header.Get("Retry-After"), c.now))}
	case answer.refused():
		return refusedError{answer.status}
	case answer.status == http.StatusBadRequest || answer.status == http.StatusNotFound:
		return errOtherModel
	}
	return errNotAccepted
}

// streamFailure finds the refusal that Codex reports inside a stream that began with 200.
func streamFailure(body []byte) error {
	for line := range strings.Lines(string(body)) {
		data, ok := strings.CutPrefix(line, "data:")
		var event object
		if !ok || json.Unmarshal([]byte(data), &event) != nil {
			continue
		}
		failure := event
		switch text(event, "type") {
		case "response.failed":
			if response := child(event, "response"); response != nil {
				failure = response
			}
		case "error":
		default:
			continue
		}
		code := text(child(failure, "error"), "code", "type")
		if code == "" {
			code = text(failure, "code")
		}
		if strings.Contains(code, "limit") {
			return limitedError{resetsIn(failure)}
		}
		return errNotAccepted
	}
	return nil
}

func resetsIn(from object) time.Duration {
	seconds, ok := number(from, "resets_in_seconds")
	if !ok {
		seconds, _ = number(child(from, "error"), "resets_in_seconds")
	}
	return time.Duration(min(max(0, seconds), maxRetryAfter.Seconds())) * time.Second
}
