package usageledger

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"slices"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/consoledata"
)

// slotSeconds is the length of one total. Every time zone starts its days and hours on a quarter
// of an hour, so these totals can be summed for any of them.
const slotSeconds = 15 * 60

// series is what one total is about.
type series struct {
	Account, Provider, Model string
}

// row is the total of one series in one slot.
type row struct {
	slot             int64
	series           uint32
	requests, failed uint32
	tokens           Tokens
	unpriced         int64
	cost             float64
}

func (r *row) add(other row) {
	r.requests += other.requests
	r.failed += other.failed
	r.tokens.Input += other.tokens.Input
	r.tokens.CacheRead += other.tokens.CacheRead
	r.tokens.CacheWrite += other.tokens.CacheWrite
	r.tokens.Output += other.tokens.Output
	r.unpriced += other.unpriced
	r.cost += other.cost
}

// day is everything recorded during one UTC day.
type day struct {
	rows     []row
	index    map[rowKey]int // nil once the day is over
	raw      []string       // ids of the raw files these rows came from
	min, max int64          // slots
}

type rowKey struct {
	slot   int64
	series uint32
}

func (d *day) add(r row) {
	if d.index == nil {
		d.index = make(map[rowKey]int, len(d.rows)+1)
		for i := range d.rows {
			d.index[rowKey{d.rows[i].slot, d.rows[i].series}] = i
		}
	}
	key := rowKey{r.slot, r.series}
	if i, ok := d.index[key]; ok {
		d.rows[i].add(r)
		return
	}
	if len(d.rows) == 0 || r.slot < d.min {
		d.min = r.slot
	}
	if len(d.rows) == 0 || r.slot > d.max {
		d.max = r.slot
	}
	d.index[key] = len(d.rows)
	d.rows = append(d.rows, r)
}

// close frees what only a growing day needs.
func (d *day) close() {
	d.index = nil
	d.rows = slices.Clip(d.rows)
}

// A finished day is saved as one JSON value per line: the header, then one array per row.
type totalsHeader struct {
	Version int      `json:"v"`
	Raw     []string `json:"raw"`
	// Series are [account, label, provider, model]. Rows name them by position.
	Series [][4]string `json:"series"`
}

const (
	totalsVersion = 1
	rowFields     = 10
)

func (l *Ledger) encodeTotals(d *day) ([]byte, error) {
	header := totalsHeader{Version: totalsVersion, Raw: d.raw, Series: [][4]string{}}
	local := map[uint32]int{}
	for _, r := range d.rows {
		if _, ok := local[r.series]; !ok {
			s := l.series[r.series]
			local[r.series] = len(header.Series)
			header.Series = append(header.Series, [4]string{s.Account, l.labels[s.Account], s.Provider, s.Model})
		}
	}
	var out bytes.Buffer
	enc := json.NewEncoder(&out)
	if err := enc.Encode(header); err != nil {
		return nil, err
	}
	for _, r := range d.rows {
		line := [rowFields]float64{
			float64(r.slot), float64(local[r.series]), float64(r.requests), float64(r.failed),
			float64(r.tokens.Input), float64(r.tokens.CacheRead), float64(r.tokens.CacheWrite), float64(r.tokens.Output),
			float64(r.unpriced), r.cost,
		}
		if err := enc.Encode(line); err != nil {
			return nil, err
		}
	}
	return out.Bytes(), nil
}

func (l *Ledger) readTotals(path string, d *day) error {
	first := true
	var header totalsHeader
	return l.eachLine(path, func(line []byte) bool {
		if first {
			first = false
			if json.Unmarshal(line, &header) != nil || header.Version != totalsVersion {
				header.Series = nil
				return false
			}
			d.raw = header.Raw
			return true
		}
		var f []float64
		if json.Unmarshal(line, &f) != nil || len(f) != rowFields || f[1] < 0 || int(f[1]) >= len(header.Series) {
			return false
		}
		s := header.Series[int(f[1])]
		d.add(row{
			slot: int64(f[0]), series: l.seriesID(series{s[0], s[2], s[3]}, s[1]),
			requests: uint32(f[2]), failed: uint32(f[3]),
			tokens:   Tokens{Input: int64(f[4]), CacheRead: int64(f[5]), CacheWrite: int64(f[6]), Output: int64(f[7])},
			unpriced: int64(f[8]), cost: f[9],
		})
		return true
	})
}

// line is one attempt in the raw file of the current day. A line with Raw set names the file.
type line struct {
	Raw       string  `json:"raw,omitempty"`
	At        int64   `json:"t,omitempty"` // Unix milliseconds
	Provider  string  `json:"p,omitempty"`
	Model     string  `json:"m,omitempty"`
	Requested string  `json:"rm,omitempty"`
	Account   string  `json:"a,omitempty"`
	Label     string  `json:"l,omitempty"`
	OK        bool    `json:"ok,omitempty"`
	Status    int     `json:"s,omitempty"`
	Input     int64   `json:"in,omitempty"`
	Read      int64   `json:"cr,omitempty"`
	Write     int64   `json:"cw,omitempty"`
	Output    int64   `json:"out,omitempty"`
	Latency   int64   `json:"ms,omitempty"`
	TTFT      int64   `json:"ttft,omitempty"`
	Cost      float64 `json:"usd,omitempty"`
	Unpriced  int64   `json:"unpriced,omitempty"` // tokens that are not in Cost
}

func newLine(e Entry) line {
	return line{
		At: e.At.UnixMilli(), Provider: e.Provider, Model: e.Model, Requested: e.RequestedModel, Account: e.Account, Label: e.Label,
		OK: e.OK, Status: e.Status, Input: e.Tokens.Input, Read: e.Tokens.CacheRead, Write: e.Tokens.CacheWrite, Output: e.Tokens.Output,
		Latency: e.Latency.Milliseconds(), TTFT: e.TTFT.Milliseconds(), Cost: e.CostUSD, Unpriced: e.Unpriced,
	}
}

func (l *Ledger) toRow(n line) row {
	r := row{
		slot: n.At / 1000 / slotSeconds, series: l.seriesID(series{n.Account, n.Provider, n.Model}, n.Label),
		tokens: Tokens{Input: n.Input, CacheRead: n.Read, CacheWrite: n.Write, Output: n.Output}, unpriced: n.Unpriced, cost: n.Cost,
	}
	if n.OK {
		r.requests = 1
	} else {
		r.failed = 1
	}
	return r
}

// readRaw adds the attempts of a raw file. It returns true, and adds nothing, when the totals
// already hold them.
func (l *Ledger) readRaw(path string, d *day) (counted bool, err error) {
	id := ""
	err = l.eachLine(path, func(text []byte) bool {
		var n line
		if json.Unmarshal(text, &n) != nil || n.Raw == "" && (n.At <= 0 || n.Provider == "") {
			return false
		}
		if n.Raw != "" {
			id = n.Raw
			counted = slices.Contains(d.raw, id)
		} else if !counted {
			d.add(l.toRow(n))
		}
		return true
	})
	if id != "" && !counted {
		d.raw = append(d.raw, id)
	}
	return counted, err
}

// eachLine reads a file line by line. A line that read refuses is counted and left out.
func (l *Ledger) eachLine(path string, read func([]byte) bool) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer func() { _ = file.Close() }()
	reader := bufio.NewReaderSize(file, 64<<10)
	for {
		text, errRead := reader.ReadBytes('\n')
		if text = bytes.TrimSpace(text); len(text) > 0 && !read(text) {
			l.damaged++
		}
		if errors.Is(errRead, io.EOF) {
			return nil
		}
		if errRead != nil {
			return errRead
		}
	}
}

func (l *Ledger) saveTotals(name string, d *day) error {
	data, err := l.encodeTotals(d)
	if err != nil {
		return err
	}
	return consoledata.WriteFile(l.totalsPath(name), data)
}
