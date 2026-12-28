package quota

import (
	"encoding/base64"
	"encoding/json"
	"math"
	"strconv"
	"strings"
	"time"
	"unicode"
)

// object is a decoded JSON object. Providers rename and drop fields without notice, so every
// read says whether the value was there.
type object = map[string]any

func child(from object, key string) object {
	value, _ := from[key].(object)
	return value
}

func children(from object, key string) []object {
	items, _ := from[key].([]any)
	var out []object
	for _, item := range items {
		if entry, ok := item.(object); ok {
			out = append(out, entry)
		}
	}
	return out
}

// text returns the first non-empty string stored under keys.
func text(from object, keys ...string) string {
	for _, key := range keys {
		if value, ok := from[key].(string); ok {
			if value = strings.TrimSpace(value); value != "" {
				return value
			}
		}
	}
	return ""
}

func number(from object, keys ...string) (float64, bool) {
	for _, key := range keys {
		var value float64
		var err error
		switch raw := from[key].(type) {
		case float64:
			value = raw
		case json.Number:
			value, err = raw.Float64()
		case string:
			value, err = strconv.ParseFloat(strings.TrimSpace(raw), 64)
		default:
			continue
		}
		if err == nil && !math.IsNaN(value) && !math.IsInf(value, 0) {
			return value, true
		}
	}
	return 0, false
}

func numberOr(from object, fallback float64, keys ...string) float64 {
	if value, ok := number(from, keys...); ok {
		return value
	}
	return fallback
}

func flag(from object, key string) bool {
	switch raw := from[key].(type) {
	case bool:
		return raw
	case float64:
		return raw != 0
	}
	return false
}

func when(value string) time.Time {
	at, err := time.Parse(time.RFC3339, value) // also reads fractions of a second
	if err != nil {
		return time.Time{}
	}
	return at.UTC()
}

// epoch reads a Unix time in seconds or milliseconds.
func epoch(value float64) time.Time {
	if value > 100_000_000_000 {
		value /= 1000
	}
	if value <= 0 || value > 100_000_000_000 {
		return time.Time{}
	}
	return time.Unix(int64(value), 0).UTC()
}

func clamp(percent float64) float64 { return min(100, max(0, percent)) }

func percentWindow(label string, minutes int, resets time.Time, used float64, known bool) Window {
	return Window{Label: label, Minutes: minutes, ResetsAt: resets, UsedPercent: clamp(used), unreadable: !known}
}

func amountWindow(label, unit string, used, total float64) Window {
	w := Window{Label: label, Unit: unit, Used: used, Total: total}
	if total > 0 {
		w.UsedPercent = clamp(used / total * 100)
	}
	return w
}

// slug turns "Weekly (Opus)" into "weekly_opus".
func slug(label string) string {
	words := strings.FieldsFunc(strings.ToLower(label), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) })
	if len(words) == 0 {
		return "limit"
	}
	return strings.Join(words, "_")
}

func capitalize(value string) string {
	words := strings.Fields(strings.NewReplacer("_", " ", "-", " ").Replace(value))
	for i, word := range words {
		runes := []rune(strings.ToLower(word))
		runes[0] = unicode.ToUpper(runes[0])
		words[i] = string(runes)
	}
	return strings.Join(words, " ")
}

// claims reads the payload of a token without checking its signature: it only names a plan and
// a workspace here, and the provider decides what the token may do.
func claims(token string) object {
	parts := strings.Split(token, ".")
	if len(parts) < 2 {
		return nil
	}
	data, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	if err != nil {
		return nil
	}
	var payload object
	_ = json.Unmarshal(data, &payload)
	return payload
}
