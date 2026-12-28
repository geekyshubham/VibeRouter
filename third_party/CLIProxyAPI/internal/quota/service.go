package quota

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	log "github.com/sirupsen/logrus"
)

// Account is a signed-in account as the auth manager knows it. Metadata holds its tokens, so an
// Account is never logged, saved or returned.
type Account struct {
	ID       string // stays the same across restarts
	Index    string
	Name     string
	Provider string
	Reader   string // see ReaderFor; empty when the provider does not say what is left
	Identity string // who it belongs to; another value means another person's limits
	Session  string // changes whenever the sign-in does
	Off      bool
	// Another program renews this sign-in, so a refused token may be fine again soon.
	RenewedElsewhere bool
	ExpiresAt        time.Time
	Metadata         map[string]any
}

// Errors Token and Renew answer with. Anything else counts as "could not be reached".
var (
	ErrSignInEnded = errors.New("the sign-in has ended")
	ErrCannotRenew = errors.New("the sign-in cannot be renewed here")
)

// Options connects the service to the rest of the server.
type Options struct {
	Dir       string // where values are saved; empty keeps them in memory only
	Accounts  func() []Account
	Token     func(ctx context.Context, id string) (string, error)
	Renew     func(ctx context.Context, id string) error
	Transport func(id string) http.RoundTripper
	Interval  func() time.Duration
	// Background checks go on without anyone looking. Elsewhere they run only while the console
	// is open, because another program already asks the same providers.
	Background bool
	// AutoStart says whether a provider's 5-hour limit is started again after it resets, and how
	// long to wait first. Only the background checks do that.
	AutoStart func(provider string) (on bool, wait time.Duration)
	Now       func() time.Time
}

const (
	maxConcurrentChecks = 4
	checkTimeout        = 90 * time.Second
	viewedFor           = 2 * time.Minute
	claudeMinimum       = 5 * time.Minute // its endpoint has a small budget
	manualMinimum       = 30 * time.Second
	signedOutInterval   = 30 * time.Minute
	backoffStart        = 5 * time.Minute
	backoffSteps        = 5 // 5, 10, 20, 40 and then 80 minutes
	tickInterval        = 15 * time.Second
)

// The states of an account's limits.
const (
	stateOK          = "ok"
	stateStale       = "stale"
	stateChecking    = "checking"
	stateNeedsSignIn = "needs_sign_in"
	stateError       = "error"
	stateNoLimits    = "no_limits"
	stateUnsupported = "unsupported"
	stateOff         = "off"
)

type reader func(*check) (Snapshot, error)

var readers = map[string]reader{
	"claude": fetchClaude, "codex": fetchCodex, "kiro": fetchKiro, "xai": fetchGrok,
	"antigravity": fetchCloudCode, "gemini-cli": fetchCloudCode,
	"zai": fetchZai, "opencode-go": fetchOpenCodeGo, "experientiallabs": fetchExperientialLabs,
}

// ReaderFor names what can read an account's limits, or "". An account with an API key of a
// provider the owner added is recognized by its address and not by its name, because the name
// is free to choose and the key must not go to another company.
func ReaderFor(provider, baseURL string, apiKey bool) string {
	provider = strings.ToLower(strings.TrimSpace(provider))
	if apiKey && baseURL != "" {
		address, err := url.Parse(baseURL)
		if err != nil {
			return ""
		}
		switch strings.ToLower(address.Hostname()) {
		case "api.z.ai", "open.bigmodel.cn":
			return "zai"
		case "opencode.ai":
			return "opencode-go"
		case "api.experientiallabs.ai":
			return "experientiallabs"
		}
		return ""
	}
	if provider == "gemini" {
		provider = "gemini-cli"
	}
	if readers[provider] == nil || (apiKey && provider != "zai") {
		return ""
	}
	return provider
}

// Label is a provider's name for people.
func Label(provider string) string {
	if name := map[string]string{
		"claude": "Claude", "codex": "Codex", "antigravity": "Antigravity", "gemini-cli": "Gemini", "gemini": "Gemini",
		"kiro": "Kiro", "xai": "Grok", "grok": "Grok", "kimi": "Kimi", "zai": "Z.ai", "opencode-go": "OpenCode Go",
		"experientiallabs": "Experiential Labs", "openrouter": "OpenRouter", "vertex": "Vertex AI", "aistudio": "AI Studio",
		"github-copilot": "GitHub Copilot", "copilot": "GitHub Copilot", "cursor": "Cursor", "qwen": "Qwen",
	}[strings.ToLower(provider)]; name != "" {
		return name
	}
	return capitalize(provider)
}

// Service checks limits and remembers the last good ones.
type Service struct {
	opt    Options
	ctx    context.Context
	cancel context.CancelFunc
	start  sync.Once
	wake   chan struct{}
	slots  chan struct{}
	checks sync.WaitGroup

	mu       sync.Mutex
	accounts map[string]*accountState
	pace     pace
	pools    map[string][]sample
	viewed   time.Time

	unsaved        bool // the last values
	unsavedHistory bool
	historySaved   time.Time
}

// accountState is what is known about one account. The first part is saved to disk.
type accountState struct {
	Identity  string    `json:"identity"`
	Last      *Snapshot `json:"last,omitempty"` // the last good values
	Tried     time.Time `json:"tried,omitzero"`
	NotBefore time.Time `json:"not_before,omitzero"`
	SlowDowns int       `json:"slow_downs,omitempty"`
	State     string    `json:"state,omitempty"` // empty before the first check
	Message   string    `json:"message,omitempty"`

	LastStart     *StartRecord `json:"last_start,omitempty"`
	StartedAt     time.Time    `json:"started_at,omitzero"`      // the last start that worked
	StartNotAgain time.Time    `json:"start_not_again,omitzero"` // after one that did not

	session string // the sign-in the last check used
	refused string // a sign-in the provider refused even after a renewal
	pending bool
	acting  bool // a start or a reset is on its way
	forget  bool // the saved resets were read before one was used
	details details
}

// New opens the saved values. Start begins the checks.
func New(opt Options) *Service {
	if opt.Now == nil {
		opt.Now = time.Now
	}
	ctx, cancel := context.WithCancel(context.Background())
	s := &Service{
		opt: opt, ctx: ctx, cancel: cancel, wake: make(chan struct{}, 1), slots: make(chan struct{}, maxConcurrentChecks),
		accounts: map[string]*accountState{}, pace: pace{}, pools: map[string][]sample{},
	}
	s.load()
	return s
}

// Start checks limits in the background until Close.
func (s *Service) Start() {
	s.start.Do(func() { go s.loop() })
}

// Close stops the checks and saves what is new.
func (s *Service) Close() {
	s.cancel()
	s.checks.Wait()
	s.save(true)
}

func (s *Service) loop() {
	tick := time.NewTicker(tickInterval)
	defer tick.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-tick.C:
		case <-s.wake:
		}
		s.mu.Lock()
		active := s.opt.Background || s.opt.Now().Sub(s.viewed) < viewedFor
		s.mu.Unlock()
		if active {
			s.checkDue(func(Account) bool { return false })
		}
		if s.opt.Background {
			s.startDue()
		}
		s.save(false)
	}
}

func (s *Service) poke() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

// Refresh checks one account now, or all of them when index is empty. Accounts that were
// checked a moment ago, or whose provider asked to wait, are left out. It reports false when
// there is no such account.
func (s *Service) Refresh(index string) bool {
	found := index == ""
	s.checkDue(func(a Account) bool {
		asked := index == "" || a.Index == index
		found = found || asked
		return asked
	})
	return found
}

// checkDue starts the checks whose time has come, and those that were asked for.
func (s *Service) checkDue(asked func(Account) bool) {
	now := s.opt.Now()
	for _, account := range s.opt.Accounts() {
		wanted := asked(account)
		if account.Off || readers[account.Reader] == nil {
			continue
		}
		s.mu.Lock()
		st := s.stateOf(account)
		if st.pending || s.ctx.Err() != nil || now.Before(st.NotBefore) || (!wanted && now.Before(s.nextCheck(account, st))) {
			s.mu.Unlock()
			continue
		}
		st.pending = true
		s.checks.Add(1)
		s.mu.Unlock()
		go s.run(account)
	}
}

// stateOf returns the entry of an account and forgets the values of whoever was in that file
// before. The caller holds mu.
func (s *Service) stateOf(account Account) *accountState {
	st := s.accounts[account.ID]
	if st == nil || (st.Identity != account.Identity && !st.pending) {
		st = &accountState{Identity: account.Identity}
		s.accounts[account.ID] = st
		delete(s.pace, account.ID)
	}
	// A new sign-in deserves a check at once. A provider that asked to wait still has to be left alone.
	if st.session != "" && st.session != account.Session && !st.pending && st.SlowDowns == 0 &&
		(st.State == stateNeedsSignIn || st.State == stateError || st.State == stateStale) {
		st.session, st.NotBefore, st.Tried = account.Session, time.Time{}, time.Time{}
	}
	return st
}

func (s *Service) interval(account Account, st *accountState) time.Duration {
	every := s.opt.Interval()
	if account.Provider == "claude" {
		every = max(every, claudeMinimum)
	}
	if st.State == stateNeedsSignIn {
		every = max(every, signedOutInterval) // only signing in again changes the answer
	}
	return every
}

func (s *Service) nextCheck(account Account, st *accountState) time.Time {
	if st.Tried.IsZero() {
		return st.NotBefore
	}
	next := st.Tried.Add(s.interval(account, st))
	if next.Before(st.NotBefore) {
		return st.NotBefore
	}
	return next
}

func (s *Service) run(account Account) {
	defer s.checks.Done()
	select {
	case s.slots <- struct{}{}:
		defer func() { <-s.slots }()
	case <-s.ctx.Done():
		return
	}
	ctx, cancel := context.WithTimeout(s.ctx, checkTimeout)
	defer cancel()
	s.mu.Lock()
	st := s.accounts[account.ID]
	if st.forget {
		delete(st.details.entries, "resets")
		st.forget = false
	}
	c := &check{ctx: ctx, account: account, details: &st.details, now: s.opt.Now(), client: newHTTPClient(s.opt.Transport(account.ID))}
	alreadyRefused := st.refused != "" && st.refused == account.Session
	s.mu.Unlock()
	defer c.client.CloseIdleConnections()
	snapshot, err := s.read(c, alreadyRefused)
	s.finish(c, st, snapshot, err)
}

func (s *Service) read(c *check, alreadyRefused bool) (snapshot Snapshot, err error) {
	err = s.withToken(c, alreadyRefused, func() (errRead error) {
		snapshot, errRead = readers[c.account.Reader](c)
		return errRead
	})
	return snapshot, err
}

// withToken asks the provider. A refused token is renewed once and tried again.
func (s *Service) withToken(c *check, alreadyRefused bool, ask func() error) error {
	once := func() error {
		token, err := s.opt.Token(c.ctx, c.account.ID)
		switch {
		case errors.Is(err, ErrSignInEnded), err == nil && token == "":
			return ErrSignInEnded
		case err != nil:
			return errUnreachable
		}
		c.token = token
		return ask()
	}
	err := once()
	var refused refusedError
	if !errors.As(err, &refused) || alreadyRefused {
		return err
	}
	switch errRenew := s.opt.Renew(c.ctx, c.account.ID); {
	case errors.Is(errRenew, ErrCannotRenew):
		return err
	case errors.Is(errRenew, ErrSignInEnded):
		return ErrSignInEnded
	case errRenew != nil:
		return errUnreachable
	}
	for _, account := range s.opt.Accounts() {
		if account.ID == c.account.ID {
			c.account = account
		}
	}
	return once()
}

// refusal says what a refused token means. Some providers refuse to show limits to a sign-in
// that works for everything else, and asking its owner to sign in again would not help.
func refusal(account Account, refused refusedError, now time.Time) (state, message string) {
	ended := refused.status == http.StatusUnauthorized || account.Reader == "kiro"
	if account.Reader == "xai" && account.ExpiresAt.After(now) {
		ended = false
	}
	if !ended {
		return stateError, Label(account.Provider) + " does not show the limits to this sign-in."
	}
	return stateNeedsSignIn, "This sign-in has ended. Sign in again."
}

func (s *Service) finish(c *check, st *accountState, snapshot Snapshot, err error) {
	now := s.opt.Now()
	account := c.account
	snapshot = snapshot.finish()
	snapshot.At = now.UTC().Truncate(time.Second)
	retryAfter, slow := c.slowedDown()

	s.mu.Lock()
	defer s.mu.Unlock()
	st.pending = false
	if s.ctx.Err() != nil {
		return // cut off by the shutdown, which says nothing about the account
	}
	st.Tried, st.session, st.refused = now, account.Session, ""
	minimum := manualMinimum
	if account.Provider == "claude" {
		minimum = claudeMinimum
	}
	st.NotBefore = now.Add(minimum)
	if slow {
		st.SlowDowns = min(st.SlowDowns+1, backoffSteps)
		st.NotBefore = now.Add(max(backoffStart<<(st.SlowDowns-1), retryDelay(retryAfter, now)))
	} else {
		st.SlowDowns = 0
	}

	var refused refusedError
	switch {
	case err == nil && snapshot.hasLimits():
		st.State, st.Message, st.Last = stateOK, snapshot.Message, &snapshot
		s.pace.record(account.ID, snapshot)
		st.proveStart(account)
	case err == nil && snapshot.Message == "":
		st.State, st.Message, st.Last = stateNoLimits, "", &snapshot
	case errors.Is(err, ErrSignInEnded):
		st.State, st.Message = stateNeedsSignIn, "This sign-in has ended. Sign in again."
	case errors.As(err, &refused):
		st.refused = account.Session
		st.State, st.Message = refusal(account, refused, now)
		if account.RenewedElsewhere && st.State == stateNeedsSignIn && st.Last != nil && st.Last.hasLimits() {
			st.State, st.Message = stateStale, "Waiting for the program that owns this sign-in to renew it."
		}
	default:
		message := snapshot.Message // limits that could not be read
		if slow || errors.Is(err, errSlowDown) {
			message = Label(account.Provider) + " asked VibeRouter to check less often."
		} else if err != nil {
			message = err.Error()
		}
		st.State, st.Message = stateError, message
		if st.Last != nil && st.Last.hasLimits() {
			st.State = stateStale
		}
	}
	if st.State != stateOK && st.State != stateNoLimits {
		log.Debugf("limits check of a %s account: %s", account.Provider, st.State)
	}
	s.unsaved = true
	if s.recordPool(account.Provider, now) {
		s.unsavedHistory = true
	}
	if s.quiet() {
		s.poke() // save
	}
}

func (s *Service) quiet() bool {
	for _, st := range s.accounts {
		if st.pending {
			return false
		}
	}
	return true
}

// recordPool adds up what a provider's accounts have left, once all of them were checked and at
// least one was read just now. The caller holds mu.
func (s *Service) recordPool(provider string, now time.Time) bool {
	var accounts []poolAccount
	fresh := false
	for _, account := range s.opt.Accounts() {
		st := s.accounts[account.ID]
		if account.Provider != provider || account.Off || st == nil {
			continue
		}
		if st.pending {
			return false
		}
		if snapshot := st.shown(); snapshot != nil {
			fresh = fresh || now.Sub(snapshot.At) < checkTimeout
			if one, ok := poolAccountOf(provider, *snapshot, now); ok {
				accounts = append(accounts, one)
			}
		}
	}
	if !fresh || len(accounts) == 0 {
		return false
	}
	s.pools[provider] = addSample(s.pools[provider], accounts, now)
	return true
}

// shown returns the values to show and count, or nil when there are none for this state.
func (st *accountState) shown() *Snapshot {
	if st.Last != nil && st.Last.hasLimits() && (st.State == stateOK || st.State == stateStale) {
		return st.Last
	}
	return nil
}

// status is the state to report for an account.
func (st *accountState) status(account Account) string {
	switch {
	case account.Off:
		return stateOff
	case readers[account.Reader] == nil:
		return stateUnsupported
	case st == nil || st.State == "":
		return stateChecking
	}
	return st.State
}

// Plan returns the plan the last check of an account found.
func (s *Service) Plan(id string) Plan {
	s.mu.Lock()
	defer s.mu.Unlock()
	if st := s.accounts[id]; st != nil && st.Last != nil {
		return st.Last.Plan
	}
	return Plan{}
}

// viewedNow keeps the checks going while someone looks, and catches up at once.
func (s *Service) viewedNow(now time.Time) {
	s.mu.Lock()
	first := now.Sub(s.viewed) >= viewedFor
	s.viewed = now
	s.mu.Unlock()
	if first {
		s.poke()
	}
}

func sortedAccounts(all []Account) []Account {
	all = slices.Clone(all)
	slices.SortFunc(all, func(a, b Account) int {
		if a.Name != b.Name {
			return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
		}
		return strings.Compare(a.ID, b.ID)
	})
	return all
}
