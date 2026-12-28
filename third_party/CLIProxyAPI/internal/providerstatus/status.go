// Package providerstatus tells whether the providers' own services are up, from their public
// status pages or, where there is none, from whether their address answers. No account or token
// is involved. It is a port of the Mac app's ProviderStatusService.swift.
package providerstatus

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
)

// Provider is one row of GET /provider-status.
type Provider struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	Covers    []string   `json:"covers"`
	Level     string     `json:"level"` // ok, minor, major, critical, maintenance or unknown
	Summary   string     `json:"summary"`
	Method    string     `json:"method"` // status_page or probe
	PageURL   string     `json:"page_url"`
	Incidents []Incident `json:"incidents"`
}

// Incident is something the provider reports itself.
type Incident struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	Status    string     `json:"status"`
	URL       string     `json:"url"`
	UpdatedAt *time.Time `json:"updated_at"`
}

// Report is the body of GET /provider-status.
type Report struct {
	CheckedAt *time.Time `json:"checked_at"`
	Providers []Provider `json:"providers"`
}

type source struct {
	id, name, page string
	covers         []string
	probes         []string // asked instead when there is no machine-readable status page
}

var sources = []source{
	{id: "openai", name: "OpenAI", page: "https://status.openai.com", covers: []string{"codex"}},
	{id: "anthropic", name: "Anthropic", page: "https://status.anthropic.com", covers: []string{"claude"}},
	{id: "github", name: "GitHub", page: "https://www.githubstatus.com", covers: []string{"github-copilot", "copilot"}},
	{id: "cursor", name: "Cursor", page: "https://status.cursor.com", covers: []string{"cursor"}},
	// status.x.ai only opens in a browser.
	{id: "xai", name: "xAI", page: "https://status.x.ai", covers: []string{"xai"},
		probes: []string{"https://api.x.ai/v1/models", "https://api.x.ai/"}},
	{id: "google", name: "Google", page: "https://status.cloud.google.com", covers: []string{"gemini-cli", "antigravity", "gemini"},
		probes: []string{"https://generativelanguage.googleapis.com/$discovery/rest?version=v1beta", "https://www.google.com/generate_204"}},
}

const (
	requestTimeout = 12 * time.Second
	maxFeed        = 2 << 20
	maxIncidents   = 8
	// A failed look is repeated sooner than a good one.
	retryInterval = time.Minute
)

// Options connects the service to the rest of the server.
type Options struct {
	Providers func() []string // ids of the providers that have accounts
	Transport func() http.RoundTripper
	Interval  func() time.Duration
	Now       func() time.Time
}

// Service answers from memory and looks again in the background when the answer is old.
type Service struct {
	opt     Options
	mu      sync.Mutex
	rows    map[string]Provider
	checked map[string]time.Time
	busy    bool
	done    sync.WaitGroup
}

func New(opt Options) *Service {
	if opt.Now == nil {
		opt.Now = time.Now
	}
	return &Service{opt: opt, rows: map[string]Provider{}, checked: map[string]time.Time{}}
}

func (s source) unknown() Provider {
	method := "status_page"
	if len(s.probes) > 0 {
		method = "probe"
	}
	return Provider{ID: s.id, Name: s.name, Covers: s.covers, Level: "unknown", Method: method, PageURL: s.page, Incidents: []Incident{}}
}

// Report never waits for a provider.
func (s *Service) Report() Report {
	connected := s.opt.Providers()
	now := s.opt.Now()
	out := Report{Providers: []Provider{}}
	var due []source
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, src := range sources {
		if !slices.ContainsFunc(src.covers, func(id string) bool { return slices.Contains(connected, id) }) {
			continue
		}
		row, known := s.rows[src.id]
		if !known {
			row = src.unknown()
		}
		out.Providers = append(out.Providers, row)
		at := s.checked[src.id]
		if !at.IsZero() && (out.CheckedAt == nil || at.Before(*out.CheckedAt)) {
			out.CheckedAt = &at // the oldest row, so the answer never claims to be newer than it is
		}
		age := s.opt.Interval()
		if row.Level == "unknown" {
			age = min(age, retryInterval)
		}
		if at.IsZero() || now.Sub(at) >= age {
			due = append(due, src)
		}
	}
	if len(due) > 0 && !s.busy {
		s.busy = true
		s.done.Go(func() { s.check(due) })
	}
	slices.SortStableFunc(out.Providers, func(a, b Provider) int { return rank(a.Level) - rank(b.Level) })
	return out
}

func rank(level string) int {
	return slices.Index([]string{"critical", "major", "minor", "maintenance", "unknown", "ok"}, level)
}

func (s *Service) check(due []source) {
	client := &http.Client{Timeout: requestTimeout, Transport: s.opt.Transport()}
	var all sync.WaitGroup
	for _, src := range due {
		all.Go(func() {
			row := src.look(client)
			s.mu.Lock()
			defer s.mu.Unlock()
			s.rows[src.id], s.checked[src.id] = row, s.opt.Now().UTC().Truncate(time.Second)
		})
	}
	all.Wait()
	s.mu.Lock()
	s.busy = false
	s.mu.Unlock()
}

func (s source) look(client *http.Client) Provider {
	row := s.unknown()
	if len(s.probes) > 0 {
		row.Level, row.Summary = probe(client, s.probes)
		return row
	}
	for _, file := range []string{"/api/v2/summary.json", "/api/v2/status.json"} {
		status, body := get(client, s.page+file)
		var feed feed
		if status != http.StatusOK || json.Unmarshal(body, &feed) != nil || feed.Status.Indicator == "" {
			continue
		}
		row.Level, row.Summary, row.Incidents = levelOf(feed.Status.Indicator), feed.Status.Description, feed.incidents()
		return row
	}
	return row
}

// feed is the format of statuspage.io, which these providers use.
type feed struct {
	Status struct {
		Indicator   string `json:"indicator"`
		Description string `json:"description"`
	} `json:"status"`
	Incidents    []feedEntry `json:"incidents"`
	Maintenances []feedEntry `json:"scheduled_maintenances"`
}

type feedEntry struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Status    string `json:"status"`
	Shortlink string `json:"shortlink"`
	UpdatedAt string `json:"updated_at"`
}

func (f feed) incidents() []Incident {
	out := []Incident{}
	add := func(e feedEntry, name, status string) {
		one := Incident{ID: e.ID, Name: e.Name, Status: status}
		if one.Name == "" {
			one.Name = name
		}
		// The link becomes clickable in the console.
		if link, err := url.Parse(e.Shortlink); err == nil && link.Scheme == "https" && link.Host != "" {
			one.URL = e.Shortlink
		}
		if at, err := time.Parse(time.RFC3339, e.UpdatedAt); err == nil {
			at = at.UTC().Truncate(time.Second)
			one.UpdatedAt = &at
		}
		out = append(out, one)
	}
	for _, e := range f.Incidents[:min(len(f.Incidents), maxIncidents)] {
		add(e, "Incident", sentence(e.Status))
	}
	for _, e := range f.Maintenances {
		if e.Status == "in_progress" || e.Status == "verifying" {
			add(e, "Maintenance", "Maintenance")
		}
	}
	return out
}

func sentence(status string) string {
	runes := []rune(strings.ReplaceAll(status, "_", " "))
	if len(runes) == 0 {
		return "Investigating"
	}
	runes[0] = unicode.ToUpper(runes[0])
	return string(runes)
}

func levelOf(indicator string) string {
	switch indicator {
	case "none":
		return "ok"
	case "minor", "major", "critical", "maintenance":
		return indicator
	}
	return "unknown"
}

// probe can only tell whether an address answers. Any answer but a server error will do: these
// ask for a sign-in. No answer at all may just as well be this computer's connection, so the
// level stays unknown then.
func probe(client *http.Client, addresses []string) (level, summary string) {
	level, summary = "unknown", "Not reachable"
	for _, address := range addresses {
		switch status, _ := get(client, address); {
		case status > 0 && status < 500:
			return "ok", "Reachable"
		case status >= 500:
			level = "major"
		}
	}
	return level, summary
}

func get(client *http.Client, address string) (int, []byte) {
	ctx, cancel := context.WithTimeout(context.Background(), requestTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return 0, nil
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Mozilla/5.0 (compatible) VibeRouter/1.0")
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil
	}
	defer func() { _ = resp.Body.Close() }()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxFeed))
	if err != nil {
		return 0, nil
	}
	return resp.StatusCode, body
}
