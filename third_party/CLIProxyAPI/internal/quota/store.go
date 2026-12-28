package quota

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"time"

	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
)

const (
	valuesFile  = "limits.json"
	historyFile = "limits-history.json"
	// The history grows to a few hundred kilobytes, which an SD card should not get every minute.
	historySaveInterval = 10 * time.Minute
)

type savedHistory struct {
	Pace  pace                `json:"pace"`
	Pools map[string][]sample `json:"pools"`
}

func (s *Service) load() {
	if s.opt.Dir == "" {
		return
	}
	read := func(name string, into any) {
		data, err := os.ReadFile(filepath.Join(s.opt.Dir, name))
		if errors.Is(err, os.ErrNotExist) {
			return
		}
		if err == nil {
			err = json.Unmarshal(data, into)
		}
		if err != nil {
			log.WithError(err).Warnf("starting without the saved %s", name)
		}
	}
	accounts, history := map[string]*accountState{}, savedHistory{}
	read(valuesFile, &accounts)
	read(historyFile, &history)
	for id, st := range accounts {
		if st != nil {
			st.restored(s.opt.Now())
			if st.Last != nil {
				if name := renamedPlans[st.Last.Plan.Label]; name != "" {
					st.Last.Plan.Label = name
				}
			}
			s.accounts[id] = st
		}
	}
	for id, limits := range history.Pace {
		if limits != nil {
			s.pace[id] = limits
		}
	}
	for provider, samples := range history.Pools {
		s.pools[provider] = samples
	}
}

// save writes what changed once no check is running. Values only: the snapshots hold no
// credentials. Accounts that were removed are left out.
func (s *Service) save(closing bool) {
	s.mu.Lock()
	nothing := !s.unsaved && !s.unsavedHistory
	s.mu.Unlock()
	if nothing || s.opt.Dir == "" {
		return
	}
	now := s.opt.Now()
	listed := map[string]bool{}
	for _, account := range s.opt.Accounts() {
		listed[account.ID] = true
	}
	var values, history []byte
	var errValues, errHistory error
	s.mu.Lock()
	if closing || s.quiet() {
		if s.unsaved && len(listed) > 0 {
			kept := map[string]*accountState{}
			for id, st := range s.accounts {
				if listed[id] {
					kept[id] = st
				}
			}
			values, errValues = json.Marshal(kept)
			s.unsaved = false
		}
		if s.unsavedHistory && len(listed) > 0 && (closing || now.Sub(s.historySaved) >= historySaveInterval) {
			for id := range s.pace {
				if !listed[id] {
					delete(s.pace, id)
				}
			}
			history, errHistory = json.Marshal(savedHistory{s.pace, s.pools})
			s.unsavedHistory, s.historySaved = false, now
		}
	}
	s.mu.Unlock()
	for _, file := range []struct {
		name string
		data []byte
		err  error
	}{{valuesFile, values, errValues}, {historyFile, history, errHistory}} {
		err := file.err
		if err == nil && file.data != nil {
			err = consoledata.WriteFile(filepath.Join(s.opt.Dir, file.name), file.data)
		}
		if err != nil {
			log.WithError(err).Warnf("could not save %s", file.name)
		}
	}
}

// currentFor is how long numbers from before a restart still count as current.
const currentFor = 30 * time.Minute

// restored prepares an entry that was saved by an earlier run.
func (st *accountState) restored(now time.Time) {
	known := st.Last != nil && st.Last.hasLimits()
	switch {
	case known && st.State == stateOK && now.Sub(st.Last.At) < currentFor:
		return
	case known:
		st.State, st.Message = stateStale, "Not checked again since VibeRouter started."
	default:
		st.State, st.Message = "", ""
	}
	st.Tried = time.Time{} // check soon; the sign-in may be a new one
}
