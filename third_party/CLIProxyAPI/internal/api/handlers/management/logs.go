package management

import (
	"errors"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/logging"
	log "github.com/sirupsen/logrus"
)

const (
	defaultLogFileName = "main.log"
	logTailBytes       = 256 * 1024
)

// defaultLogLines is how many lines GetLogs returns when the caller sets no limit.
const defaultLogLines = 1000

// logFolder returns the log folder, or answers the request itself when logs are unavailable.
func (h *Handler) logFolder(c *gin.Context) (string, bool) {
	if h == nil || h.cfg == nil {
		c.JSON(http.StatusServiceUnavailable, gin.H{"error": notReadyMessage})
		return "", false
	}
	dir := strings.TrimSpace(h.logDirectory())
	if dir == "" {
		c.JSON(http.StatusInternalServerError, gin.H{"error": logsUnreadableMessage})
		return "", false
	}
	return dir, true
}

func logsUnreadable(c *gin.Context, err error) {
	log.WithError(err).Error("failed to read the log files")
	c.JSON(http.StatusInternalServerError, gin.H{"error": logsUnreadableMessage})
}

// GetLogs returns the newest log lines, oldest first. "limit" caps how many, and "after" (a
// Unix time) leaves out older ones. The console polls this, so it reads the files from the end
// and stops as soon as it has enough.
func (h *Handler) GetLogs(c *gin.Context) {
	dir, ok := h.logFolder(c)
	if !ok {
		return
	}
	if !h.cfg.LoggingToFile {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Logging to a file is off. Turn it on to see logs here."})
		return
	}
	limit, err := parseLimit(c.Query("limit"))
	if err != nil {
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	cutoff := parseCutoff(c.Query("after"))
	if limit == 0 && cutoff == 0 {
		limit = defaultLogLines
	}

	files, err := h.collectLogFiles(dir)
	if err != nil && !os.IsNotExist(err) {
		logsUnreadable(c, err)
		return
	}
	lines, latest, err := newestLogLines(files, limit, cutoff)
	if err != nil {
		logsUnreadable(c, err)
		return
	}
	c.JSON(http.StatusOK, gin.H{
		"lines":            lines,
		"line-count":       len(lines),
		"latest-timestamp": max(latest, cutoff),
	})
}

// DeleteLogs removes all rotated log files and truncates the active log.
func (h *Handler) DeleteLogs(c *gin.Context) {
	dir, ok := h.logFolder(c)
	if !ok {
		return
	}
	entries, err := os.ReadDir(dir)
	if err != nil && !os.IsNotExist(err) {
		logsUnreadable(c, err)
		return
	}

	removed := 0
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		if entry.Name() == defaultLogFileName {
			err = os.Truncate(path, 0)
		} else if isRotatedLogFile(entry.Name()) {
			err = os.Remove(path)
			removed++
		} else {
			continue
		}
		if err != nil && !os.IsNotExist(err) {
			log.WithError(err).Error("failed to clear the log files")
			c.JSON(http.StatusInternalServerError, gin.H{"error": "Some log files could not be cleared. Check that VibeRouter can change its logs folder."})
			return
		}
	}

	c.JSON(http.StatusOK, gin.H{"success": true, "removed": removed})
}

// GetRequestErrorLogs lists error request log files when RequestLog is disabled.
// It returns an empty list when RequestLog is enabled.
func (h *Handler) GetRequestErrorLogs(c *gin.Context) {
	dir, ok := h.logFolder(c)
	if !ok {
		return
	}
	if h.cfg.RequestLog {
		c.JSON(http.StatusOK, gin.H{"files": []any{}})
		return
	}
	entries, err := os.ReadDir(dir)
	if err != nil && !os.IsNotExist(err) {
		logsUnreadable(c, err)
		return
	}

	type errorLog struct {
		Name     string `json:"name"`
		Size     int64  `json:"size"`
		Modified int64  `json:"modified"`
	}

	files := make([]errorLog, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || !isErrorLogFile(entry.Name()) {
			continue
		}
		info, errInfo := entry.Info()
		if errInfo != nil {
			continue // removed by the cleaner since the listing
		}
		files = append(files, errorLog{
			Name:     entry.Name(),
			Size:     info.Size(),
			Modified: info.ModTime().Unix(),
		})
	}

	sort.Slice(files, func(i, j int) bool { return files[i].Modified > files[j].Modified })

	c.JSON(http.StatusOK, gin.H{"files": files})
}

// GetRequestLogByID finds and downloads a request log file by its request ID.
// The ID is matched against the suffix of log file names (format: *-{requestID}.log).
func (h *Handler) GetRequestLogByID(c *gin.Context) {
	requestID := strings.TrimSpace(c.Param("id"))
	if requestID == "" {
		requestID = strings.TrimSpace(c.Query("id"))
	}
	if requestID == "" {
		c.JSON(http.StatusBadRequest, gin.H{"error": "Say which request to show."})
		return
	}
	h.sendLogFile(c, func(name string) bool { return strings.HasSuffix(name, "-"+requestID+".log") })
}

// DownloadRequestErrorLog downloads a specific error request log file by name.
func (h *Handler) DownloadRequestErrorLog(c *gin.Context) {
	wanted := strings.TrimSpace(c.Param("name"))
	h.sendLogFile(c, func(name string) bool { return name == wanted && isErrorLogFile(name) })
}

// sendLogFile sends the first file in the log folder that matches. Only listed names are
// opened, so a request cannot name a path outside the folder.
func (h *Handler) sendLogFile(c *gin.Context, match func(name string) bool) {
	dir, ok := h.logFolder(c)
	if !ok {
		return
	}
	entries, err := os.ReadDir(dir)
	if err != nil && !os.IsNotExist(err) {
		logsUnreadable(c, err)
		return
	}
	for _, entry := range entries {
		if entry.Type().IsRegular() && match(entry.Name()) {
			c.FileAttachment(filepath.Join(dir, entry.Name()), entry.Name())
			return
		}
	}
	c.JSON(http.StatusNotFound, gin.H{"error": logNotFoundMessage})
}

func isErrorLogFile(name string) bool {
	return strings.HasPrefix(name, "error-") && strings.HasSuffix(name, ".log")
}

func (h *Handler) logDirectory() string {
	if h == nil {
		return ""
	}
	if h.logDir != "" {
		return h.logDir
	}
	return logging.ResolveLogDirectory(h.cfg)
}

// collectLogFiles lists the log files, newest first.
func (h *Handler) collectLogFiles(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	type candidate struct {
		path  string
		order int64
	}
	cands := make([]candidate, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if name == defaultLogFileName {
			cands = append(cands, candidate{path: filepath.Join(dir, name), order: 0})
			continue
		}
		if order, ok := rotationOrder(name); ok && !strings.HasSuffix(name, ".gz") {
			cands = append(cands, candidate{path: filepath.Join(dir, name), order: order})
		}
	}
	sort.Slice(cands, func(i, j int) bool { return cands[i].order < cands[j].order })
	paths := make([]string, 0, len(cands))
	for i := range cands {
		paths = append(paths, cands[i].path)
	}
	return paths, nil
}

// newestLogLines returns up to limit lines newer than cutoff, oldest first, and the time of
// the newest line. Files are given newest first. Zero means no limit or no cutoff.
func newestLogLines(files []string, limit int, cutoff int64) ([]string, int64, error) {
	lines, latest := []string{}, int64(0)
	for _, path := range files {
		found, newest, more, err := logFileTail(path, limit-len(lines), cutoff)
		if err != nil {
			return nil, 0, err
		}
		lines = append(found, lines...)
		latest = max(latest, newest)
		if !more || (limit > 0 && len(lines) >= limit) {
			break
		}
	}
	return lines, latest, nil
}

// logFileTail reads the end of one file: at most want lines (when positive) that are newer
// than cutoff. more is false once it has met a line that is not newer.
func logFileTail(path string, want int, cutoff int64) (lines []string, newest int64, more bool, err error) {
	file, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, 0, true, nil // rotated away since the listing
		}
		return nil, 0, false, err
	}
	defer func() { _ = file.Close() }()
	info, err := file.Stat()
	if err != nil {
		return nil, 0, false, err
	}

	for length := int64(logTailBytes); ; length *= 2 {
		length = min(length, info.Size())
		data := make([]byte, length)
		n, errRead := file.ReadAt(data, info.Size()-length)
		if errRead != nil && errRead != io.EOF {
			return nil, 0, false, errRead
		}
		text := string(data[:n])
		whole := length == info.Size()
		if !whole {
			// The first line is cut off unless the read happened to start on one.
			_, text, _ = strings.Cut(text, "\n")
		}

		lines, newest, more = nil, 0, true
		for line := range strings.Lines(text) {
			line = strings.TrimRight(line, "\r\n")
			if at := parseTimestamp(line); at > 0 {
				newest = max(newest, at)
				if cutoff > 0 && at <= cutoff {
					lines, more = nil, false
					continue
				}
			} else if cutoff > 0 && len(lines) == 0 {
				continue // continues a line that was left out
			}
			lines = append(lines, line)
		}
		if whole || !more || (want > 0 && len(lines) >= want) {
			if want > 0 && len(lines) > want {
				lines = lines[len(lines)-want:]
			}
			return lines, newest, more, nil
		}
	}
}

func parseCutoff(raw string) int64 {
	value := strings.TrimSpace(raw)
	if value == "" {
		return 0
	}
	ts, err := strconv.ParseInt(value, 10, 64)
	if err != nil || ts <= 0 {
		return 0
	}
	return ts
}

func parseLimit(raw string) (int, error) {
	value := strings.TrimSpace(raw)
	if value == "" {
		return 0, nil
	}
	limit, err := strconv.Atoi(value)
	if err != nil || limit <= 0 {
		return 0, errors.New("Set how many log lines to show, for example 200.")
	}
	return limit, nil
}

func parseTimestamp(line string) int64 {
	if strings.HasPrefix(line, "[") {
		line = line[1:]
	}
	if len(line) < 19 {
		return 0
	}
	candidate := line[:19]
	t, err := time.ParseInLocation("2006-01-02 15:04:05", candidate, time.Local)
	if err != nil {
		return 0
	}
	return t.Unix()
}

func isRotatedLogFile(name string) bool {
	if _, ok := rotationOrder(name); ok {
		return true
	}
	return false
}

func rotationOrder(name string) (int64, bool) {
	if order, ok := numericRotationOrder(name); ok {
		return order, true
	}
	if order, ok := timestampRotationOrder(name); ok {
		return order, true
	}
	return 0, false
}

func numericRotationOrder(name string) (int64, bool) {
	if !strings.HasPrefix(name, defaultLogFileName+".") {
		return 0, false
	}
	suffix := strings.TrimPrefix(name, defaultLogFileName+".")
	if suffix == "" {
		return 0, false
	}
	n, err := strconv.Atoi(suffix)
	if err != nil {
		return 0, false
	}
	return int64(n), true
}

func timestampRotationOrder(name string) (int64, bool) {
	ext := filepath.Ext(defaultLogFileName)
	base := strings.TrimSuffix(defaultLogFileName, ext)
	if base == "" {
		return 0, false
	}
	prefix := base + "-"
	if !strings.HasPrefix(name, prefix) {
		return 0, false
	}
	clean := strings.TrimPrefix(name, prefix)
	if strings.HasSuffix(clean, ".gz") {
		clean = strings.TrimSuffix(clean, ".gz")
	}
	if ext != "" {
		if !strings.HasSuffix(clean, ext) {
			return 0, false
		}
		clean = strings.TrimSuffix(clean, ext)
	}
	if clean == "" {
		return 0, false
	}
	if idx := strings.IndexByte(clean, '.'); idx != -1 {
		clean = clean[:idx]
	}
	parsed, err := time.ParseInLocation("2006-01-02T15-04-05", clean, time.Local)
	if err != nil {
		return 0, false
	}
	return math.MaxInt64 - parsed.Unix(), true
}
