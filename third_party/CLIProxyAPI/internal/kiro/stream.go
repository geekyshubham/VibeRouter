package kiro

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/google/uuid"
)

const (
	maxFrameBytes = 16_000_000
	bytesPerToken = 5
)

var (
	errMalformed = &Error{Status: http.StatusBadGateway, Message: "Kiro returned a malformed event stream. Retry the turn."}
	errTruncated = &Error{Status: http.StatusBadGateway, Message: "Kiro's response ended before the last event completed. Retry the turn."}
)

// Error is a failure reported by Kiro. Message keeps Kiro's own codes.
type Error struct {
	Status  int
	Message string
}

func (e *Error) Error() string { return e.Message }

func (e *Error) mentions(codes ...string) bool {
	upper := strings.ToUpper(e.Message)
	for _, code := range codes {
		if strings.Contains(upper, code) {
			return true
		}
	}
	return false
}

func (e *Error) TooLong() bool {
	return e.mentions("CONTENT_LENGTH_EXCEEDS_THRESHOLD", "PROMPT_TOO_LONG")
}

func (e *Error) RefusesModelFields() bool {
	return strings.Contains(e.Message, "additionalModelRequestFields")
}

// Public returns the status and message for the client, worded so the auth manager picks the
// right cooldown and only fails over when another account can help.
func (e *Error) Public() (int, string) {
	switch {
	case e.mentions("MONTHLY_REQUEST_COUNT", "MONTHLY REQUEST LIMIT") || e.Status == http.StatusPaymentRequired:
		return http.StatusPaymentRequired, "This Kiro account has used its monthly allowance. Add another Kiro account in VibeRouter, or wait until it resets."
	case e.mentions("INVALID_MODEL_ID", "MODEL_NOT_SUPPORTED"):
		return http.StatusBadRequest, "The requested model is not supported by this Kiro account. Choose another model."
	case e.TooLong():
		return http.StatusBadRequest, InvalidRequest("prompt is too long: this conversation exceeds Kiro's input limit. Compact it or start a new one, then try again.")
	}
	message := e.Message
	if message == "" || strings.Contains(message, "{") || e.mentions("EXCEPTION") {
		switch {
		case e.Status == http.StatusUnauthorized || e.Status == http.StatusForbidden:
			message = "Kiro did not accept this sign-in. Sign in to Kiro again in VibeRouter."
		case e.Status == http.StatusTooManyRequests:
			message = "Kiro is limiting requests right now. Wait a minute, then try again."
		case e.Status >= 400 && e.Status < 500:
			message = "Kiro did not accept this request. Start a new conversation or choose another model. VibeRouter's log has the details."
		default:
			message = "Kiro had a problem while answering. Try again."
		}
	}
	if e.Status == http.StatusBadRequest {
		message = InvalidRequest(message)
	}
	return e.Status, message
}

// InvalidRequest wraps a message as an Anthropic invalid_request_error body.
func InvalidRequest(message string) string {
	data, _ := Marshal(object{"type": "error", "error": object{"type": "invalid_request_error", "message": message}})
	return string(data)
}

type Frame struct {
	Event   string
	Payload object
}

// ReadFrame reads one AWS event-stream message. It returns io.EOF at a clean end.
func ReadFrame(reader io.Reader) (Frame, error) {
	var prelude [12]byte
	if _, err := io.ReadFull(reader, prelude[:]); err != nil {
		if errors.Is(err, io.ErrUnexpectedEOF) {
			return Frame{}, errTruncated
		}
		return Frame{}, err
	}
	total, headerLength := int(binary.BigEndian.Uint32(prelude[:4])), int(binary.BigEndian.Uint32(prelude[4:8]))
	if total < 16 || total > maxFrameBytes || headerLength > total-16 {
		return Frame{}, errMalformed
	}
	rest := make([]byte, total-12)
	if _, err := io.ReadFull(reader, rest); err != nil {
		if errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, io.EOF) {
			return Frame{}, errTruncated
		}
		return Frame{}, err
	}
	event, ok := eventName(rest[:headerLength])
	if !ok || event == "" {
		return Frame{}, errMalformed
	}
	frame := Frame{Event: event, Payload: object{}}
	if body := rest[headerLength : len(rest)-4]; len(body) > 0 {
		if err := json.Unmarshal(body, &frame.Payload); err != nil {
			return Frame{}, errMalformed
		}
	}
	return frame, nil
}

func eventName(headers []byte) (string, bool) {
	event := ""
	for len(headers) > 0 {
		nameLength := int(headers[0])
		if len(headers) < nameLength+2 {
			return "", false
		}
		name, kind := string(headers[1:1+nameLength]), headers[1+nameLength]
		headers = headers[2+nameLength:]
		length := 0
		switch kind {
		case 0, 1:
		case 2:
			length = 1
		case 3:
			length = 2
		case 4:
			length = 4
		case 5, 8:
			length = 8
		case 9:
			length = 16
		case 6, 7:
			if len(headers) < 2 {
				return "", false
			}
			length = int(binary.BigEndian.Uint16(headers))
			headers = headers[2:]
		default:
			return "", false
		}
		if len(headers) < length {
			return "", false
		}
		if kind == 7 && (name == ":event-type" || name == ":exception-type" || name == ":error-code") {
			event = string(headers[:length])
		}
		headers = headers[length:]
	}
	return event, true
}

func (f Frame) failure() *Error {
	kind := strings.ToLower(f.Event)
	if !strings.Contains(kind, "exception") && !strings.Contains(kind, "error") {
		return nil
	}
	details, _ := Marshal(f.Payload)
	failure := &Error{Status: http.StatusBadGateway, Message: f.Event + ": " + string(details)}
	switch {
	case failure.mentions("MONTHLY_REQUEST_COUNT", "MONTHLY REQUEST LIMIT"):
		failure.Status = http.StatusPaymentRequired
	case strings.Contains(kind, "throttl"):
		failure.Status = http.StatusTooManyRequests
	case strings.Contains(kind, "unauthor"):
		failure.Status = http.StatusUnauthorized
	case strings.Contains(kind, "accessdenied"):
		failure.Status = http.StatusForbidden
	case strings.Contains(kind, "validation"):
		failure.Status = http.StatusBadRequest
	}
	return failure
}

type ToolCall struct {
	ID        string
	Name      string
	Arguments string
	completed bool
}

type Usage struct {
	Input      int
	Output     int
	CacheRead  int
	CacheWrite int
}

// Reply collects a Kiro answer and applies max_tokens and stop_sequences, which Kiro lacks.
type Reply struct {
	Text         string
	ToolCalls    []*ToolCall
	Usage        Usage
	StopSequence string

	cutReason      string
	reported       bool
	reasoningBytes int
	maxBytes       int
	usedBytes      int
	stops          []string
	held           string
}

func NewReply(request *Request, inputTokens int) *Reply {
	reply := &Reply{stops: request.StopSequences, Usage: Usage{Input: inputTokens}}
	if request.MaxTokens > 0 {
		reply.maxBytes = request.MaxTokens * bytesPerToken
	}
	return reply
}

// LimitReached reports whether generation can be cancelled.
func (r *Reply) LimitReached() bool {
	return r.cutReason == "max_tokens" || r.cutReason == "stop_sequence"
}

func (r *Reply) StopReason() string {
	switch {
	case r.cutReason != "":
		return r.cutReason
	case len(r.ToolCalls) > 0:
		return "tool_use"
	}
	return "end_turn"
}

// Add consumes a frame and returns the text the client may see now.
func (r *Reply) Add(frame Frame) (string, error) {
	if failure := frame.failure(); failure != nil {
		return "", failure
	}
	reason := text(frame.Payload["stopReason"])
	if reason == "" {
		reason = text(frame.Payload["stop_reason"])
	}
	visible := ""
	switch frame.Event {
	case "assistantResponseEvent":
		visible = r.admit(text(frame.Payload["content"]))
	case "reasoningContentEvent":
		value := text(frame.Payload["text"])
		if value == "" {
			value = text(frame.Payload["redactedContent"])
		}
		r.reasoningBytes += len(value)
	case "metadataEvent", "messageMetadataEvent":
		r.readUsage(frame.Payload)
	case "toolUseEvent":
		r.addToolUse(frame.Payload)
	}
	if strings.EqualFold(reason, "max_tokens") && r.cutReason == "" {
		r.cutReason = "max_tokens"
	}
	return visible, nil
}

func (r *Reply) addToolUse(payload object) {
	id := text(payload["toolUseId"])
	if id == "" {
		return
	}
	var call *ToolCall
	for _, known := range r.ToolCalls {
		if known.ID == id {
			call = known
		}
	}
	if call == nil {
		call = &ToolCall{ID: id}
		r.ToolCalls = append(r.ToolCalls, call)
	}
	if name := text(payload["name"]); name != "" {
		call.Name = name
	}
	fragment := text(payload["input"])
	call.Arguments += fragment
	r.usedBytes += len(fragment)
	if stop, _ := payload["stop"].(bool); stop {
		call.completed = true
	}
	if r.maxBytes > 0 && r.usedBytes > r.maxBytes {
		r.cutReason = "max_tokens"
	}
}

func (r *Reply) admit(value string) string {
	if r.LimitReached() {
		return ""
	}
	if len(r.stops) == 0 {
		return r.count(value)
	}
	r.held += value
	first, stop := -1, ""
	for _, candidate := range r.stops {
		if at := strings.Index(r.held, candidate); at >= 0 && (first < 0 || at < first) {
			first, stop = at, candidate
		}
	}
	if first >= 0 {
		visible := r.count(r.held[:first])
		r.held = ""
		if !r.LimitReached() {
			r.cutReason, r.StopSequence = "stop_sequence", stop
		}
		return visible
	}
	keep := 0
	for _, candidate := range r.stops {
		for length := min(len(candidate)-1, len(r.held)); length > keep; length-- {
			if strings.HasSuffix(r.held, candidate[:length]) {
				keep = length
				break
			}
		}
	}
	visible := r.held[:len(r.held)-keep]
	r.held = r.held[len(r.held)-keep:]
	return r.count(visible)
}

func (r *Reply) count(value string) string {
	if r.maxBytes > 0 && len(value) > r.maxBytes-r.usedBytes {
		r.cutReason = "max_tokens"
		value = strings.ToValidUTF8(value[:max(0, r.maxBytes-r.usedBytes)], "")
	}
	r.usedBytes += len(value)
	r.Text += value
	return value
}

// Finish returns text held back for a stop sequence and rejects incomplete answers, so a
// half-written tool call is never run.
func (r *Reply) Finish() (string, error) {
	rest := ""
	if !r.LimitReached() && r.held != "" {
		rest, r.held = r.count(r.held), ""
	}
	if r.cutReason != "" {
		var complete []*ToolCall
		for _, call := range r.ToolCalls {
			if call.completed {
				complete = append(complete, call)
			}
		}
		r.ToolCalls = complete
	}
	if r.Text == "" && len(r.ToolCalls) == 0 && r.cutReason == "" {
		return "", &Error{Status: http.StatusBadGateway, Message: "Kiro returned an empty response. Retry the turn."}
	}
	for _, call := range r.ToolCalls {
		if call.Arguments == "" && call.completed {
			call.Arguments = "{}"
		}
		var arguments object
		if !call.completed || call.Name == "" || json.Unmarshal([]byte(call.Arguments), &arguments) != nil || arguments == nil {
			return "", &Error{Status: http.StatusBadGateway, Message: "Kiro returned an incomplete tool call. Retry the turn."}
		}
	}
	if !r.reported || r.Usage.Output == 0 {
		written := len(r.Text) + r.reasoningBytes
		for _, call := range r.ToolCalls {
			written += len(call.Arguments)
		}
		r.Usage.Output = max(1, written/4)
	}
	return rest, nil
}

func (r *Reply) readUsage(payload object) {
	source := payload
	for _, key := range []string{"tokenUsage", "usage"} {
		if nested, ok := payload[key].(object); ok {
			source = nested
			break
		}
	}
	if metadata, ok := payload["metadata"].(object); ok {
		if nested, isObject := metadata["tokenUsage"].(object); isObject {
			source = nested
		}
	}
	number := func(keys ...string) (int, bool) {
		for _, key := range keys {
			if value, ok := source[key].(float64); ok {
				return max(0, int(value)), true
			}
		}
		return 0, false
	}
	reads, _ := number("cacheReadInputTokens", "cache_read_input_tokens")
	writes, _ := number("cacheWriteInputTokens", "cache_write_input_tokens", "cacheCreationInputTokens")
	output, _ := number("outputTokens", "output_tokens")
	input, exact := number("uncachedInputTokens", "uncached_input_tokens")
	if !exact {
		if input, _ = number("inputTokens", "input_tokens"); input >= reads+writes {
			input -= reads + writes
		}
	}
	if input+output+reads+writes > 0 {
		r.Usage = Usage{Input: input, Output: output, CacheRead: reads, CacheWrite: writes}
		r.reported = true
	}
}

func (u Usage) json() object {
	return object{
		"input_tokens": u.Input, "output_tokens": u.Output,
		"cache_read_input_tokens": u.CacheRead, "cache_creation_input_tokens": u.CacheWrite,
	}
}

// Writer renders a reply as Anthropic server-sent events.
type Writer struct {
	Model       string
	InputTokens int
	id          string
	opened      bool
	textOpen    bool
}

func NewWriter(model string, inputTokens int) *Writer {
	return &Writer{Model: model, InputTokens: inputTokens, id: "msg_" + strings.ReplaceAll(uuid.NewString(), "-", "")[:24]}
}

func event(name string, body object) []byte {
	body["type"] = name
	data, _ := Marshal(body)
	return fmt.Appendf(nil, "event: %s\ndata: %s\n\n", name, data)
}

func (w *Writer) Open() [][]byte {
	if w.opened {
		return nil
	}
	w.opened = true
	return [][]byte{event("message_start", object{"message": object{
		"id": w.id, "type": "message", "role": "assistant", "model": w.Model, "content": []any{},
		"stop_reason": nil, "stop_sequence": nil, "usage": Usage{Input: w.InputTokens}.json(),
	}})}
}

func (w *Writer) Text(value string) [][]byte {
	if value == "" {
		return nil
	}
	events := w.Open()
	if !w.textOpen {
		w.textOpen = true
		events = append(events, event("content_block_start", object{"index": 0, "content_block": object{"type": "text", "text": ""}}))
	}
	return append(events, event("content_block_delta", object{"index": 0, "delta": object{"type": "text_delta", "text": value}}))
}

func (w *Writer) Close(reply *Reply) [][]byte {
	events, index := w.Open(), 0
	if w.textOpen {
		events = append(events, event("content_block_stop", object{"index": 0}))
		index = 1
	}
	for _, call := range reply.ToolCalls {
		events = append(events,
			event("content_block_start", object{"index": index, "content_block": object{"type": "tool_use", "id": call.ID, "name": call.Name, "input": object{}}}),
			event("content_block_delta", object{"index": index, "delta": object{"type": "input_json_delta", "partial_json": call.Arguments}}),
			event("content_block_stop", object{"index": index}))
		index++
	}
	return append(events,
		event("message_delta", object{
			"delta": object{"stop_reason": reply.StopReason(), "stop_sequence": reply.stopSequence()},
			"usage": reply.Usage.json(),
		}),
		event("message_stop", object{}))
}

// Message renders a reply as one Anthropic message.
func (w *Writer) Message(reply *Reply) []byte {
	content := []any{}
	if reply.Text != "" || len(reply.ToolCalls) == 0 {
		content = append(content, object{"type": "text", "text": reply.Text})
	}
	for _, call := range reply.ToolCalls {
		content = append(content, object{"type": "tool_use", "id": call.ID, "name": call.Name, "input": json.RawMessage(call.Arguments)})
	}
	data, _ := Marshal(object{
		"id": w.id, "type": "message", "role": "assistant", "model": w.Model, "content": content,
		"stop_reason": reply.StopReason(), "stop_sequence": reply.stopSequence(), "usage": reply.Usage.json(),
	})
	return data
}

func (r *Reply) stopSequence() any {
	if r.StopSequence == "" {
		return nil
	}
	return r.StopSequence
}
