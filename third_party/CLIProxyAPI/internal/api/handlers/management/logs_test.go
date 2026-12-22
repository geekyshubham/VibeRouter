package management

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
)

func writeLog(t *testing.T, path string, lines ...string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
}

func getLogs(t *testing.T, h *Handler, query string) (lines []string, latest int64) {
	t.Helper()
	rec := call(t, h.GetLogs, http.MethodGet, query, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("logs%s: %d %s", query, rec.Code, rec.Body)
	}
	var body struct {
		Lines  []string `json:"lines"`
		Latest int64    `json:"latest-timestamp"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	return body.Lines, body.Latest
}

func newLogHandler(dir string) *Handler {
	return &Handler{cfg: &config.Config{LoggingToFile: true}, logDir: dir}
}

func TestGetLogsReadsTheNewestLinesAcrossFiles(t *testing.T) {
	dir := t.TempDir()
	h := newLogHandler(dir)
	if lines, _ := getLogs(t, h, ""); len(lines) != 0 {
		t.Fatalf("empty folder: %v", lines)
	}
	writeLog(t, filepath.Join(dir, "main-2026-01-01T00-00-00.000.log"), "[2026-01-01 00:00:01] a", "[2026-01-01 00:00:02] b")
	writeLog(t, filepath.Join(dir, "main-2026-01-02T00-00-00.000.log"), "[2026-01-02 00:00:01] c", "  more c", "[2026-01-02 00:00:02] d")
	writeLog(t, filepath.Join(dir, "main.log"), "[2026-01-03 00:00:01] e")

	at := func(day, second int) int64 { return time.Date(2026, 1, day, 0, 0, second, 0, time.Local).Unix() }
	for _, test := range []struct {
		query string
		want  string
	}{
		{"?limit=2", "d|e"},
		{"?limit=4", "c|  more c|d|e"},
		{"", "a|b|c|  more c|d|e"},
		{fmt.Sprintf("?after=%d", at(2, 1)), "d|e"},
		{fmt.Sprintf("?limit=1&after=%d", at(1, 1)), "e"},
		{fmt.Sprintf("?after=%d", at(3, 1)), ""},
	} {
		lines, latest := getLogs(t, h, test.query)
		short := make([]string, 0, len(lines))
		for _, line := range lines {
			if _, text, ok := strings.Cut(line, "] "); ok {
				line = text
			}
			short = append(short, line)
		}
		if got := strings.Join(short, "|"); got != test.want || latest != at(3, 1) {
			t.Errorf("logs%s = %q at %d, want %q at %d", test.query, got, latest, test.want, at(3, 1))
		}
	}
	if rec := call(t, h.GetLogs, http.MethodGet, "?limit=none", ""); rec.Code != http.StatusBadRequest {
		t.Errorf("bad limit: %d", rec.Code)
	}
}

func TestGetLogsReadsOnlyTheEndOfBigFiles(t *testing.T) {
	dir := t.TempDir()
	var lines []string
	for i := range 60_000 {
		lines = append(lines, fmt.Sprintf("[2026-01-01 00:00:01] line %d", i))
	}
	writeLog(t, filepath.Join(dir, "main.log"), lines...)
	// An older file that cannot be read shows that it is left alone.
	old := filepath.Join(dir, "main-2025-01-01T00-00-00.000.log")
	writeLog(t, old, "old")
	if err := os.Chmod(old, 0); err != nil {
		t.Fatal(err)
	}

	h := newLogHandler(dir)
	for _, limit := range []int{1, 500, 20_000} {
		got, _ := getLogs(t, h, fmt.Sprintf("?limit=%d", limit))
		if !slices.Equal(got, lines[len(lines)-limit:]) {
			t.Errorf("limit %d: got %d lines, first %q", limit, len(got), got[0])
		}
	}
	if got, _ := getLogs(t, h, ""); len(got) != defaultLogLines {
		t.Errorf("no limit: got %d lines", len(got))
	}
}

func TestDownloadRequestErrorLogSendsOnlyErrorLogs(t *testing.T) {
	dir := t.TempDir()
	writeLog(t, filepath.Join(dir, "error-v1-abc.log"), "details")
	writeLog(t, filepath.Join(dir, "main.log"), "main")
	h := newLogHandler(dir)
	for name, want := range map[string]int{"error-v1-abc.log": 200, "main.log": 404, "../error-v1-abc.log": 404, "": 404} {
		if rec := callWithParam(t, h.DownloadRequestErrorLog, "name", name); rec.Code != want {
			t.Errorf("%q: %d, want %d", name, rec.Code, want)
		}
	}
	if rec := callWithParam(t, h.GetRequestLogByID, "id", "abc"); rec.Code != 200 || !strings.Contains(rec.Body.String(), "details") {
		t.Errorf("by id: %d %s", rec.Code, rec.Body)
	}
}
