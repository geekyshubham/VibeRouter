// Package usageledger records what went through this server: one line for each attempt at a
// provider, later compacted to totals per quarter of an hour. The totals stay in memory, so the
// console never waits for the disk.
package usageledger

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	log "github.com/sirupsen/logrus"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/pricing"
	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
)

const (
	recentLimit = 500
	flushEvery  = 30 * time.Second // SD cards wear out, so lines are written together
	flushBytes  = 64 << 10
	maxPending  = 1 << 20 // kept while the disk is full

	dayLayout    = "2006-01-02"
	rawSuffix    = ".jsonl"
	totalsSuffix = ".totals"
)

// Options connect the ledger to the rest of the server.
type Options struct {
	Dir       string // created when needed
	Recording func() bool
	KeepDays  func() int
	// Cost is pricing.Book.Cost.
	Cost func(model string, tokens pricing.Tokens, billing pricing.Billing, at time.Time) (usd float64, unpriced int64, ok bool)
	// Account names the account behind an auth id. False when it is gone.
	Account func(authID string) (name, label string, ok bool)
	Now     func() time.Time // time.Now unless a test sets it
}

// Ledger is a usage.Plugin. It is safe for concurrent use.
type Ledger struct {
	opts Options
	stop chan struct{}
	done chan struct{}

	mu        sync.RWMutex
	series    []series
	seriesIDs map[series]uint32
	labels    map[string]string // the last label seen for each account
	days      map[string]*day   // by UTC day
	damaged   int
	updatedAt time.Time

	recent []Entry // a ring, see next
	next   int
	lastID int64

	today   string
	file    *os.File
	pending []byte
	failing bool // the last write failed, so the log is not filled with the same warning
	closed  bool
}

// Open reads the history in opts.Dir, compacts finished days and starts the timer that writes to
// disk. A file that cannot be read is logged and left out.
func Open(opts Options) *Ledger {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	l := &Ledger{
		opts: opts, stop: make(chan struct{}), done: make(chan struct{}),
		seriesIDs: map[series]uint32{}, labels: map[string]string{}, days: map[string]*day{},
	}
	l.today = l.utcDay()
	l.load()
	l.dropOldLocked()
	go l.run()
	return l
}

func (l *Ledger) utcDay() string { return l.opts.Now().UTC().Format(dayLayout) }

func (l *Ledger) rawPath(name string) string { return filepath.Join(l.opts.Dir, name+rawSuffix) }

func (l *Ledger) totalsPath(name string) string { return filepath.Join(l.opts.Dir, name+totalsSuffix) }

// dayFiles lists the days with a file of this kind, oldest first.
func (l *Ledger) dayFiles(suffix string) []string {
	entries, err := os.ReadDir(l.opts.Dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		log.WithError(err).Warn("the usage history could not be listed")
	}
	var names []string
	for _, entry := range entries {
		name, ok := strings.CutSuffix(entry.Name(), suffix)
		if _, errDay := time.Parse(dayLayout, name); ok && errDay == nil {
			names = append(names, name)
		}
	}
	return names
}

func (l *Ledger) load() {
	for _, name := range l.dayFiles(totalsSuffix) {
		d := &day{}
		if err := l.readTotals(l.totalsPath(name), d); err != nil {
			log.WithError(err).Warnf("the usage of %s could not be read", name)
		}
		d.close()
		l.days[name] = d
	}
	for _, name := range l.dayFiles(rawSuffix) {
		d := l.day(name)
		counted, err := l.readRaw(l.rawPath(name), d)
		if err != nil {
			log.WithError(err).Warnf("the usage of %s could not be read", name)
			continue // the file stays, so a later start can read it
		}
		if counted || name != l.today {
			l.compactLocked(name)
		}
	}
	for _, d := range l.days {
		if len(d.rows) > 0 {
			if at := time.Unix((d.max+1)*slotSeconds, 0); at.After(l.updatedAt) {
				l.updatedAt = at
			}
		}
	}
	if now := l.opts.Now(); l.updatedAt.After(now) {
		l.updatedAt = now
	}
	if l.damaged > 0 {
		log.Warnf("%d damaged lines were left out of the usage history", l.damaged)
	}
}

func (l *Ledger) day(name string) *day {
	d := l.days[name]
	if d == nil {
		d = &day{}
		l.days[name] = d
	}
	return d
}

func (l *Ledger) seriesID(s series, label string) uint32 {
	if label != "" || l.labels[s.Account] == "" {
		l.labels[s.Account] = label
	}
	id, ok := l.seriesIDs[s]
	if !ok {
		id = uint32(len(l.series))
		l.series = append(l.series, s)
		l.seriesIDs[s] = id
	}
	return id
}

// HandleUsage records one attempt.
func (l *Ledger) HandleUsage(_ context.Context, record usage.Record) {
	if !l.opts.Recording() {
		return
	}
	at := l.opts.Now()
	tokens, billing := measure(record)
	asked := record.RequestedAt
	if asked.IsZero() || asked.After(at) {
		asked = at
	}
	usd, unpriced, priced := l.opts.Cost(record.Model, tokens, billing, asked)
	name, label, ok := l.opts.Account(record.AuthID)
	if !ok {
		// Source is the email of an OAuth account, but the key itself of an API key.
		name = record.AuthID
		if record.AuthType == "oauth" {
			label = record.Source
		}
	}
	status := record.Fail.StatusCode
	if !record.Failed {
		status = 200
	}
	l.add(Entry{
		At: at, Provider: providerID(record), Model: record.Model, RequestedModel: record.Alias, Account: name, Label: label,
		OK: !record.Failed, Status: status, LimitNamed: status == 429 && namesLimit(record.Fail.Body), Latency: record.Latency, TTFT: record.TTFT,
		Tokens: Tokens{
			Input: tokens.Input, CacheRead: tokens.CacheRead, CacheWrite: tokens.CacheWrite + tokens.CacheWrite1h,
			Output: tokens.Output + tokens.ImageOutput + tokens.UnknownOutput,
		},
		CostUSD: usd, Priced: priced, Unpriced: unpriced,
	})
}

func (l *Ledger) add(e Entry) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.turnDayLocked()
	l.lastID++
	e.ID = l.lastID
	if len(l.recent) < recentLimit {
		l.recent = append(l.recent, e)
	} else {
		l.recent[l.next] = e
	}
	l.next = (l.next + 1) % recentLimit

	n := newLine(e)
	l.day(l.today).add(l.toRow(n))
	l.updatedAt = e.At
	l.queueLocked(n)
	if len(l.pending) >= flushBytes || l.closed {
		l.flushLocked()
	}
}

func (l *Ledger) queueLocked(n line) {
	text, err := json.Marshal(n)
	if err != nil {
		return
	}
	if len(l.pending) > maxPending {
		return // the disk has refused writes for a long time; the totals in memory stay right
	}
	l.pending = append(append(l.pending, text...), '\n')
}

func (l *Ledger) run() {
	defer close(l.done)
	ticker := time.NewTicker(flushEvery)
	defer ticker.Stop()
	for {
		select {
		case <-l.stop:
			return
		case <-ticker.C:
			l.mu.Lock()
			l.turnDayLocked()
			l.flushLocked()
			l.mu.Unlock()
		}
	}
}

// turnDayLocked compacts the day that ended.
func (l *Ledger) turnDayLocked() {
	today := l.utcDay()
	if today == l.today {
		return
	}
	l.flushLocked()
	ended := l.today
	l.today = today
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	l.pending = nil // anything the disk refused is in the totals
	l.compactLocked(ended)
	l.dropOldLocked()
}

// compactLocked replaces a finished day's lines with its totals. The totals name the raw file they
// hold, so a stop between the two steps does not count it twice.
func (l *Ledger) compactLocked(name string) {
	d := l.days[name]
	if d == nil {
		return
	}
	d.close()
	if len(d.rows) > 0 {
		if err := l.saveTotals(name, d); err != nil {
			log.WithError(err).Warnf("the usage of %s could not be compacted", name)
			return
		}
	}
	if err := os.Remove(l.rawPath(name)); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.WithError(err).Warnf("the usage lines of %s could not be removed", name)
	}
}

func (l *Ledger) openFileLocked() error {
	if l.file != nil {
		return nil
	}
	if err := os.MkdirAll(l.opts.Dir, 0o700); err != nil {
		return err
	}
	file, err := os.OpenFile(l.rawPath(l.today), os.O_CREATE|os.O_RDWR|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	info, err := file.Stat()
	if err != nil {
		_ = file.Close()
		return err
	}
	var start []byte
	if size := info.Size(); size == 0 {
		id := rand.Text()
		d := l.day(l.today)
		d.raw = append(d.raw, id)
		start, _ = json.Marshal(line{Raw: id})
		start = append(start, '\n')
	} else {
		last := make([]byte, 1)
		if _, err = file.ReadAt(last, size-1); err == nil && last[0] != '\n' {
			start = []byte{'\n'} // the power went out in the middle of a line
		}
	}
	l.pending = append(start, l.pending...)
	l.file = file
	return nil
}

func (l *Ledger) flushLocked() {
	if len(l.pending) == 0 {
		return
	}
	err := l.openFileLocked()
	if err == nil {
		var n int
		n, err = l.file.Write(l.pending)
		l.pending = l.pending[n:]
	}
	if err != nil {
		if !l.failing {
			log.WithError(err).Warn("usage could not be written to disk")
		}
		l.failing = true
		return
	}
	l.failing = false
	l.pending = nil
}

// dropOldLocked removes days past the limit. One more UTC day is kept, because the first day of a
// range can start on the UTC day before it.
func (l *Ledger) dropOldLocked() {
	oldest := l.opts.Now().UTC().AddDate(0, 0, -l.opts.KeepDays()).Format(dayLayout)
	for name := range l.days {
		if name >= oldest || name == l.today {
			continue
		}
		delete(l.days, name)
		l.removeFiles(name)
	}
}

func (l *Ledger) removeFiles(name string) {
	for _, path := range []string{l.rawPath(name), l.totalsPath(name)} {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.WithError(err).Warnf("the usage of %s could not be removed", name)
		}
	}
}

// DropOld applies a changed number of days to keep.
func (l *Ledger) DropOld() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.dropOldLocked()
}

// Clear forgets everything recorded so far, also on disk.
func (l *Ledger) Clear() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	l.pending = nil
	l.series, l.seriesIDs, l.labels = nil, map[series]uint32{}, map[string]string{}
	l.days, l.recent, l.next, l.updatedAt = map[string]*day{}, nil, 0, time.Time{}
	var failed []error
	for _, suffix := range []string{rawSuffix, totalsSuffix} {
		for _, name := range l.dayFiles(suffix) {
			if err := os.Remove(filepath.Join(l.opts.Dir, name+suffix)); err != nil && !errors.Is(err, os.ErrNotExist) {
				failed = append(failed, err)
			}
		}
	}
	return errors.Join(failed...)
}

// Close writes what is waiting. An attempt that arrives later is written at once.
func (l *Ledger) Close() {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	close(l.stop)
	l.flushLocked()
	l.mu.Unlock()
	<-l.done
}

// Bytes is the size of the history on disk, with the lines about to be written.
func (l *Ledger) Bytes() int64 {
	l.mu.RLock()
	total := int64(len(l.pending))
	l.mu.RUnlock()
	entries, _ := os.ReadDir(l.opts.Dir)
	for _, entry := range entries {
		if info, err := entry.Info(); err == nil && !entry.IsDir() {
			total += info.Size()
		}
	}
	return total
}

// Recent returns the last attempts, the newest first.
func (l *Ledger) Recent(limit int) []Entry {
	l.mu.RLock()
	defer l.mu.RUnlock()
	out := slices.Concat(l.recent[min(l.next, len(l.recent)):], l.recent[:min(l.next, len(l.recent))])
	slices.Reverse(out)
	return out[:min(limit, len(out))]
}
