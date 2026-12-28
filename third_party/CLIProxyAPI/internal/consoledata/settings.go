package consoledata

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// Settings are the choices the console saves for itself.
type Settings struct {
	UsageRecording       bool `json:"usage_recording"`
	UsageKeepDays        int  `json:"usage_keep_days"`
	LimitsRefreshMinutes int  `json:"limits_refresh_minutes"`
	StatusRefreshMinutes int  `json:"status_refresh_minutes"`
	PricesAutoUpdate     bool `json:"prices_auto_update"`
	// Start Codex's 5-hour limit again after it resets.
	AutoStartCodex       bool `json:"auto_start_codex"`
	AutoStartWaitMinutes int  `json:"auto_start_wait_minutes"`
}

// Patch changes the settings that are not nil.
type Patch struct {
	UsageRecording       *bool `json:"usage_recording"`
	UsageKeepDays        *int  `json:"usage_keep_days"`
	LimitsRefreshMinutes *int  `json:"limits_refresh_minutes"`
	StatusRefreshMinutes *int  `json:"status_refresh_minutes"`
	PricesAutoUpdate     *bool `json:"prices_auto_update"`
	AutoStartCodex       *bool `json:"auto_start_codex"`
	AutoStartWaitMinutes *int  `json:"auto_start_wait_minutes"`
}

// ErrOutOfRange marks a value the owner can correct. Its text is meant for a person.
var ErrOutOfRange = errors.New("out of range")

// Defaults are the settings before the owner changes anything.
func Defaults() Settings {
	return Settings{UsageRecording: true, UsageKeepDays: 400, LimitsRefreshMinutes: 5, StatusRefreshMinutes: 10, PricesAutoUpdate: true, AutoStartWaitMinutes: 3}
}

// Store reads and saves the settings file. It is safe for concurrent use.
type Store struct {
	mu       sync.RWMutex
	path     string
	settings Settings
}

// OpenStore loads settings.json from dir. A missing file gives the defaults. A damaged file
// or value also gives the default, and the error says so, so the server can still start.
func OpenStore(dir string) (*Store, error) {
	s := &Store{path: filepath.Join(dir, "settings.json"), settings: Defaults()}
	data, err := os.ReadFile(s.path)
	if errors.Is(err, os.ErrNotExist) {
		return s, nil
	}
	if err != nil {
		return s, fmt.Errorf("read the console settings: %w", err)
	}
	var patch Patch
	if err = json.Unmarshal(data, &patch); err != nil {
		return s, fmt.Errorf("read the console settings: %w", err)
	}
	next, err := apply(s.settings, patch)
	if err != nil {
		return s, fmt.Errorf("read the console settings: %w", err)
	}
	s.settings = next
	return s, nil
}

// Get returns the current settings.
func (s *Store) Get() Settings {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.settings
}

// Update checks and saves a change. Nothing changes when a value is refused or saving fails.
func (s *Store) Update(patch Patch) (Settings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	next, err := apply(s.settings, patch)
	if err != nil {
		return s.settings, err
	}
	data, err := json.MarshalIndent(next, "", "  ")
	if err != nil {
		return s.settings, err
	}
	if err = WriteFile(s.path, append(data, '\n')); err != nil {
		return s.settings, fmt.Errorf("save the console settings: %w", err)
	}
	s.settings = next
	return next, nil
}

func apply(s Settings, p Patch) (Settings, error) {
	for _, field := range []struct {
		value    *int
		target   *int
		min, max int
		text     string
	}{
		{p.UsageKeepDays, &s.UsageKeepDays, 7, 400, "Keep usage for 7 to 400 days."},
		{p.LimitsRefreshMinutes, &s.LimitsRefreshMinutes, 2, 30, "Check limits every 2 to 30 minutes."},
		{p.StatusRefreshMinutes, &s.StatusRefreshMinutes, 2, 60, "Check provider status every 2 to 60 minutes."},
		{p.AutoStartWaitMinutes, &s.AutoStartWaitMinutes, 0, 60, "Wait 0 to 60 minutes after the reset."},
	} {
		if field.value == nil {
			continue
		}
		if *field.value < field.min || *field.value > field.max {
			return s, rangeError(field.text)
		}
		*field.target = *field.value
	}
	for _, field := range []struct{ value, target *bool }{
		{p.UsageRecording, &s.UsageRecording}, {p.PricesAutoUpdate, &s.PricesAutoUpdate},
		{p.AutoStartCodex, &s.AutoStartCodex},
	} {
		if field.value != nil {
			*field.target = *field.value
		}
	}
	return s, nil
}

type rangeError string

func (e rangeError) Error() string        { return string(e) }
func (e rangeError) Is(target error) bool { return target == ErrOutOfRange }

// AutoStart says whether the 5-hour limit of a provider is started again after it resets, and
// how long to wait first.
func (s Settings) AutoStart(provider string) (bool, time.Duration) {
	return provider == "codex" && s.AutoStartCodex, time.Duration(s.AutoStartWaitMinutes) * time.Minute
}
