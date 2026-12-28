package quota

import (
	"encoding/binary"
	"math"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
)

var grokHeaders = map[string]string{
	"Content-Type": "application/grpc-web+proto", "Accept": "*/*", "x-grpc-web": "1", "x-user-agent": "connect-es/2.1.1",
	"Origin": "https://grok.com", "Referer": "https://grok.com/?_s=usage", "User-Agent": "VibeRouter/1.0",
}

// emptyMessage is a gRPC-web frame around a request without fields.
var emptyMessage = []byte{0, 0, 0, 0, 0}

func fetchGrok(c *check) (Snapshot, error) {
	answer, err := c.send(http.MethodPost, "https://grok.com/grok_api_v2.GrokBuildBilling/GetGrokCreditsConfig", emptyMessage, grokHeaders)
	if err != nil {
		return Snapshot{}, err
	}
	if answer.refused() {
		return Snapshot{}, refusedError{answer.status}
	}
	if !answer.ok() {
		return Snapshot{}, noAnswer("Grok")
	}
	if status := grpcStatus(answer); status == 16 || status == 7 {
		return Snapshot{}, refusedError{http.StatusUnauthorized}
	} else if status != 0 {
		return Snapshot{}, noAnswer("Grok")
	}
	window, ok := grokWindow(answer.body, c.now)
	if !ok {
		return Snapshot{}, noAnswer("Grok")
	}
	out := Snapshot{Windows: []Window{window}, Plan: Plan{Type: "grok", Label: "Grok"}}
	if resets, ok := hourly(c, "resets", func() (*Resets, bool) {
		list, errList := c.send(http.MethodPost, "https://grok.com/prod_mc_billing.ConsumerUiSvc/GetRemainingResets", emptyMessage, grokHeaders)
		if errList != nil || !list.ok() || grpcStatus(list) != 0 {
			return nil, false
		}
		return grokResets(list.body, c.now), true
	}); ok {
		out.Resets = resets
	}
	return out, nil
}

// grpcStatus reads the call's own status, from the trailer in the body or, for a reply without
// a body, from the HTTP headers.
func grpcStatus(answer reply) int {
	raw := answer.header.Get("grpc-status")
	_, trailers := grpcFrames(answer.body)
	for _, trailer := range trailers {
		for line := range strings.Lines(string(trailer)) {
			if name, value, ok := strings.Cut(line, ":"); ok && strings.EqualFold(strings.TrimSpace(name), "grpc-status") {
				raw = value
			}
		}
	}
	status, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil {
		return 0
	}
	return status
}

// grpcFrames splits a gRPC-web body into messages and trailers. A frame that was cut off is ignored.
func grpcFrames(body []byte) (messages, trailers [][]byte) {
	for len(body) >= 5 {
		length := uint64(binary.BigEndian.Uint32(body[1:5]))
		if length > uint64(len(body)-5) {
			break
		}
		frame := body[5 : 5+length]
		if body[0]&0x80 == 0 {
			messages = append(messages, frame)
		} else {
			trailers = append(trailers, frame)
		}
		body = body[5+length:]
	}
	return messages, trailers
}

// The billing messages have no published definition. A field is found by its path of numbers.
type protoField struct {
	path   []uint64
	varint uint64
	float  float64 // NaN unless the field is a 32-bit value
}

const maxProtoDepth = 5

func protoFields(message []byte, path []uint64) []protoField {
	var out []protoField
	for len(message) > 0 {
		key, n := binary.Uvarint(message)
		if n <= 0 || key>>3 == 0 {
			message = message[1:] // not a field; look for the next one
			continue
		}
		rest := message[n:]
		here := append(slices.Clone(path), key>>3)
		switch key & 7 {
		case 0:
			value, size := binary.Uvarint(rest)
			if size <= 0 {
				message = message[1:]
				continue
			}
			out = append(out, protoField{path: here, varint: value, float: math.NaN()})
			message = rest[size:]
		case 1:
			if len(rest) < 8 {
				return out
			}
			message = rest[8:]
		case 2:
			length, size := binary.Uvarint(rest)
			if size <= 0 || length > uint64(len(rest)-size) {
				message = message[1:]
				continue
			}
			inner := rest[size : uint64(size)+length]
			if len(here) < maxProtoDepth {
				out = append(out, protoFields(inner, here)...)
			}
			message = rest[uint64(size)+length:]
		case 5:
			if len(rest) < 4 {
				return out
			}
			out = append(out, protoField{path: here, float: float64(math.Float32frombits(binary.LittleEndian.Uint32(rest)))})
			message = rest[4:]
		default:
			message = message[1:]
		}
	}
	return out
}

// grokWindow reads the usage: percent at 1.1, the current period at 1.8 (type 1 monthly or 2
// weekly, start, end), and an older start and end at 1.4 and 1.5.
func grokWindow(body []byte, now time.Time) (Window, bool) {
	messages, trailers := grpcFrames(body)
	if len(messages) == 0 && len(trailers) == 0 {
		messages = [][]byte{body}
	}
	var fields []protoField
	for _, message := range messages {
		fields = append(fields, protoFields(message, nil)...)
	}
	varint := func(path ...uint64) (uint64, bool) {
		for _, f := range fields {
			if math.IsNaN(f.float) && slices.Equal(f.path, path) {
				return f.varint, true
			}
		}
		return 0, false
	}
	stamp := func(paths ...[]uint64) time.Time {
		for _, path := range paths {
			if at, ok := varint(path...); ok && at >= 1_700_000_000 && at <= 2_100_000_000 {
				return time.Unix(int64(at), 0).UTC()
			}
		}
		return time.Time{}
	}
	start := stamp([]uint64{1, 8, 2, 1}, []uint64{1, 4, 1})
	reset := stamp([]uint64{1, 8, 3, 1}, []uint64{1, 5, 1})

	label, minutes := "Credits", 0
	switch kind, _ := varint(1, 8, 1); kind {
	case 1:
		label, minutes = "Monthly", oneMonth
	case 2:
		label, minutes = "Weekly", oneWeek
	default:
		// The time left before a reset is not the length of the limit, so both ends are needed.
		if start.IsZero() || reset.IsZero() {
			break
		}
		switch length := reset.Sub(start); {
		case (length - fiveHours*time.Minute).Abs() < time.Minute:
			label, minutes = "5-hour", fiveHours
		case (length - oneWeek*time.Minute).Abs() < time.Minute:
			label, minutes = "Weekly", oneWeek
		case length >= 28*24*time.Hour && length <= 31*24*time.Hour:
			label, minutes = "Monthly", oneMonth
		}
	}

	sent := false
	for _, f := range fields {
		if math.IsNaN(f.float) || !slices.Equal(f.path, []uint64{1, 1}) {
			continue
		}
		sent = true
		if f.float >= 0 && f.float <= 100 {
			return percentWindow(label, minutes, reset, f.float, true), true
		}
	}
	// A total of zero is left out of the message. Only a running, known period can mean that.
	if !sent && reset.After(now) && minutes > 0 {
		return percentWindow(label, minutes, reset, 0, true), true
	}
	return Window{}, false
}

// grokResets counts the saved resets that can be used now: field 10 repeated, each with an id
// at 10, and the start and end of its validity at 20 and 30.
func grokResets(body []byte, now time.Time) *Resets {
	out := &Resets{}
	messages, _ := grpcFrames(body)
	for _, message := range messages {
		for len(message) > 0 {
			number, inner, rest, ok := nextProtoMessage(message)
			if !ok {
				break
			}
			message = rest
			if number != 10 || inner == nil {
				continue
			}
			hasID, from, until := false, time.Time{}, time.Time{}
			for token := inner; len(token) > 0; {
				field, value, more, okField := nextProtoMessage(token)
				if !okField {
					break
				}
				token = more
				switch field {
				case 10:
					hasID = len(value) > 0
				case 20:
					from = protoTime(value)
				case 30:
					until = protoTime(value)
				}
			}
			if !hasID || from.After(now) || (!until.IsZero() && !until.After(now)) {
				continue
			}
			out.Available++
			if !until.IsZero() && (out.NextExpiresAt.IsZero() || until.Before(out.NextExpiresAt)) {
				out.NextExpiresAt = until
			}
		}
	}
	return out
}

// nextProtoMessage reads one field. value is set only for text and nested messages.
func nextProtoMessage(message []byte) (field uint64, value, rest []byte, ok bool) {
	key, n := binary.Uvarint(message)
	if n <= 0 || key>>3 == 0 {
		return 0, nil, nil, false
	}
	field, rest = key>>3, message[n:]
	skip := 0
	switch key & 7 {
	case 0:
		if _, skip = binary.Uvarint(rest); skip <= 0 {
			return 0, nil, nil, false
		}
	case 1:
		skip = 8
	case 2:
		length, size := binary.Uvarint(rest)
		if size <= 0 || length > uint64(len(rest)-size) {
			return 0, nil, nil, false
		}
		end := uint64(size) + length
		return field, rest[size:end], rest[end:], true
	case 5:
		skip = 4
	default:
		return 0, nil, nil, false
	}
	if skip > len(rest) {
		return 0, nil, nil, false
	}
	return field, nil, rest[skip:], true
}

func protoTime(message []byte) time.Time {
	key, n := binary.Uvarint(message)
	if n <= 0 || key != 1<<3 {
		return time.Time{}
	}
	seconds, size := binary.Uvarint(message[n:])
	if size <= 0 || seconds < 1_500_000_000 || seconds > 4_000_000_000 {
		return time.Time{}
	}
	return time.Unix(int64(seconds), 0).UTC()
}
