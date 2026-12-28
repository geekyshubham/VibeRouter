package providerstatus

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type answers func(*http.Request) (int, string)

func (f answers) RoundTrip(r *http.Request) (*http.Response, error) {
	status, body := f(r)
	if status == 0 {
		return nil, fmt.Errorf("offline")
	}
	return &http.Response{StatusCode: status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
}

func newService(f answers, providers ...string) (*Service, *atomic.Int64) {
	var passed atomic.Int64 // seconds
	return New(Options{
		Providers: func() []string { return providers },
		Transport: func() http.RoundTripper { return f },
		Interval:  func() time.Duration { return 10 * time.Minute },
		Now:       func() time.Time { return time.Unix(1_800_000_000+passed.Load(), 0) },
	}), &passed
}

func TestStatusPagesAndProbes(t *testing.T) {
	var calls atomic.Int32
	s, passed := newService(func(r *http.Request) (int, string) {
		if r.Header.Get("Authorization") != "" {
			t.Error("a token was sent")
		}
		calls.Add(1)
		switch r.URL.Host {
		case "status.anthropic.com":
			return 200, `{"status":{"indicator":"minor","description":"Partially degraded"},
				"incidents":[{"id":"x1","name":"Elevated errors","status":"investigating","shortlink":"https://stspg.io/x1","updated_at":"2026-12-28T07:00:00.123Z"},
					{"id":"x2","name":"Odd link","status":"in_progress","shortlink":"javascript:alert(1)"}],
				"scheduled_maintenances":[{"id":"m1","name":"Later","status":"scheduled"},{"id":"m2","name":"Now","status":"in_progress"}]}`
		case "status.openai.com":
			if strings.HasSuffix(r.URL.Path, "/status.json") {
				return 200, `{"status":{"indicator":"none","description":"All Systems Operational"}}`
			}
			return 503, ""
		case "api.x.ai":
			return 401, `{"error":"no-credentials"}`
		}
		return 0, ""
	}, "claude", "codex", "xai", "gemini-cli", "kiro")

	first := s.Report()
	if first.CheckedAt != nil || len(first.Providers) != 4 || first.Providers[0].Level != "unknown" {
		t.Fatalf("%+v", first)
	}
	s.done.Wait()
	got := s.Report()
	s.done.Wait()
	by := map[string]Provider{}
	for _, p := range got.Providers {
		by[p.ID] = p
	}
	claude := by["anthropic"]
	if got.Providers[0].ID != "anthropic" || claude.Level != "minor" || claude.Summary != "Partially degraded" || claude.Method != "status_page" || len(claude.Incidents) != 3 {
		t.Fatalf("%+v", claude)
	}
	if one := claude.Incidents[0]; one.Status != "Investigating" || one.URL != "https://stspg.io/x1" || one.UpdatedAt == nil {
		t.Fatalf("%+v", one)
	}
	if claude.Incidents[1].URL != "" || claude.Incidents[2].Status != "Maintenance" {
		t.Fatalf("%+v", claude.Incidents)
	}
	if by["openai"].Level != "ok" || by["openai"].Incidents == nil {
		t.Fatalf("%+v", by["openai"])
	}
	if x := by["xai"]; x.Level != "ok" || x.Method != "probe" || x.Summary != "Reachable" {
		t.Fatalf("%+v", x)
	}
	if g := by["google"]; g.Level != "unknown" || g.Summary != "Not reachable" {
		t.Fatalf("being offline is not an outage at Google: %+v", g)
	}

	before := calls.Load()
	s.Report()
	s.done.Wait()
	if calls.Load() != before {
		t.Fatal("a fresh answer was looked up again")
	}
	passed.Store(601)
	s.Report()
	s.done.Wait()
	if calls.Load() == before {
		t.Fatal("an old answer was not looked up again")
	}
}

func TestNoAccountsNoRequests(t *testing.T) {
	s, _ := newService(func(*http.Request) (int, string) { t.Error("nothing to ask"); return 0, "" }, "kiro")
	data, err := json.Marshal(s.Report())
	if err != nil || string(data) != `{"checked_at":null,"providers":[]}` {
		t.Fatalf("%s %v", data, err)
	}
}

func TestAReportDoesNotWait(t *testing.T) {
	release := make(chan struct{})
	s, _ := newService(func(*http.Request) (int, string) { <-release; return 0, "" }, "claude")
	for range 3 {
		started := time.Now()
		s.Report()
		if time.Since(started) > 200*time.Millisecond {
			t.Fatal("the report waited")
		}
	}
	close(release)
	s.done.Wait()
}
