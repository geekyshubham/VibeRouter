package kiro

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"image"
	"image/png"
	"io"
	"strings"
	"testing"
)

func translate(t *testing.T, messages string, extra string) (*Request, error) {
	t.Helper()
	return Translate([]byte(`{"messages":`+messages+extra+`}`), "claude-sonnet-5")
}

func mustTranslate(t *testing.T, messages string, extra string) *Request {
	t.Helper()
	request, err := translate(t, messages, extra)
	if err != nil {
		t.Fatal(err)
	}
	return request
}

func pngData(width, height int) string {
	var buffer bytes.Buffer
	_ = png.Encode(&buffer, image.NewRGBA(image.Rect(0, 0, width, height)))
	return base64.StdEncoding.EncodeToString(buffer.Bytes())
}

func imageBlock(data string) string {
	return `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"` + data + `"}}`
}

func toolTurn(content string) string {
	return `[{"role":"user","content":"Look"},{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"n":12345678901234567}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":[` + content + `]}]}]`
}

func TestToolRoundTripStaysPaired(t *testing.T) {
	request := mustTranslate(t, toolTurn(`{"type":"text","text":"done"}`), "")
	conversation := request.Payload.Conversation
	uses := conversation.History[1].Assistant.ToolUses
	results := conversation.Current.User.Context.ToolResults
	if len(uses) != 1 || len(results) != 1 || uses[0].ID != results[0].ID || results[0].Content[0].Text != "done" {
		t.Fatalf("unpaired: %+v %+v", uses, results)
	}
	if data, _ := Marshal(uses[0].Input); string(data) != `{"n":12345678901234567}` {
		t.Fatalf("number changed: %s", data)
	}
	if tools := conversation.Current.User.Context.Tools; len(tools) != 1 || tools[0].Spec.Name != "Read" {
		t.Fatalf("history tool is not advertised: %+v", tools)
	}
}

func TestOrphanedAndUnansweredToolsAreRepaired(t *testing.T) {
	request := mustTranslate(t, `[{"role":"user","content":"a"},{"role":"assistant","content":"b"},{"role":"user","content":[{"type":"tool_result","tool_use_id":"lost","content":"x"}]}]`, "")
	if uses := request.Payload.Conversation.History[1].Assistant.ToolUses; len(uses) != 1 || uses[0].ID != "lost" || uses[0].Name != "unknown_tool" {
		t.Fatalf("no synthetic call: %+v", uses)
	}
	request = mustTranslate(t, `[{"role":"user","content":"a"},{"role":"assistant","content":[{"type":"text","text":"b"},{"type":"tool_use","id":"u","name":"Bash","input":{}}]},{"role":"user","content":"never mind"}]`, "")
	if entry := request.Payload.Conversation.History[1].Assistant; len(entry.ToolUses) != 0 || strings.Contains(entry.Content, "Bash") {
		t.Fatalf("unanswered call kept: %+v", entry)
	}
	request = mustTranslate(t, `[{"role":"user","content":[{"type":"tool_result","tool_use_id":"lost","content":"x"}]}]`, "")
	if request.Payload.Conversation.Current.User.Context != nil {
		t.Fatal("a result without any history was kept")
	}
}

func TestOldToolCallsBecomeText(t *testing.T) {
	messages := strings.TrimSuffix(toolTurn(`{"type":"text","text":"old output"}`), "]") + `,{"role":"assistant","content":"ok"},{"role":"user","content":"next"}]`
	history := mustTranslate(t, messages, "").Payload.Conversation.History
	if len(history) != 4 || !strings.Contains(history[1].Assistant.Content, "[Called Read:") || !strings.Contains(history[2].User.Content, "[Read result: old output]") {
		t.Fatalf("unexpected history: %+v", history)
	}
	for i, entry := range history {
		if (entry.User != nil) != (i%2 == 0) {
			t.Fatal("history does not alternate")
		}
	}
}

func TestSystemPromptAndLaterInstructions(t *testing.T) {
	request := mustTranslate(t, `[{"role":"user","content":"Hello"},{"role":"system","content":"French"},{"role":"assistant","content":"Bonjour"},{"role":"user","content":"Now"}]`, `,"system":[{"type":"text","text":"Rules"}]`)
	first := request.Payload.Conversation.History[0].User.Content
	if !strings.HasPrefix(first, "Rules\n\nHello") || !strings.Contains(first, "French") {
		t.Fatalf("instructions lost: %q", first)
	}
}

func TestToolChoice(t *testing.T) {
	tools := `,"tools":[{"name":"Read","input_schema":{"type":"object"}},{"name":"Bash","input_schema":{"type":"object"}}],"tool_choice":`
	message := `[{"role":"user","content":"Hi"}]`
	if user := mustTranslate(t, message, tools+`{"type":"none"}`).Payload.Conversation.Current.User; user.Context != nil {
		t.Fatal("tools were offered")
	}
	user := mustTranslate(t, message, tools+`{"type":"tool","name":"Bash"}`).Payload.Conversation.Current.User
	if len(user.Context.Tools) != 1 || !strings.Contains(user.Content, `calling the tool "Bash"`) {
		t.Fatalf("choice ignored: %+v", user)
	}
	if _, err := translate(t, message, tools+`{"type":"tool","name":"Nope"}`); err == nil {
		t.Fatal("an unknown tool was accepted")
	}
}

func TestImages(t *testing.T) {
	data := pngData(40, 40)
	request := mustTranslate(t, toolTurn(imageBlock(data)), "")
	wire, _ := Marshal(request.Payload)
	if strings.Count(string(wire), data) != 1 || !strings.Contains(string(wire), "[Image attached]") {
		t.Fatal("the image must be sent once and never as text")
	}
	plain := mustTranslate(t, toolTurn(`{"type":"text","text":"x"}`), "").EstimatedInputTokens()
	if extra := request.EstimatedInputTokens() - plain; extra < 1_500 || extra > 1_800 {
		t.Fatalf("image counted as %d tokens", extra)
	}
	large := mustTranslate(t, `[{"role":"user","content":[`+imageBlock(pngData(3000, 1500))+`]}]`, "").Payload.Conversation.Current.User.Images[0]
	raw, _ := base64.StdEncoding.DecodeString(large.Source.Bytes)
	config, format, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil || format != "jpeg" || config.Width != 1568 || config.Height != 784 {
		t.Fatalf("not scaled: %v %s %+v", err, format, config)
	}
}

func TestUnreadableAttachments(t *testing.T) {
	for _, block := range []string{
		imageBlock("bm90IGFuIGltYWdl"),
		`{"type":"document","source":{"type":"url","url":"https://example.com/a.pdf"}}`,
		`{"type":"document","source":{"type":"base64","media_type":"application/pdf","data":"bm90IGEgcGRm"}}`,
		`{"type":"container_upload","file_id":"f1"}`,
	} {
		if _, err := translate(t, `[{"role":"user","content":[`+block+`]}]`, ""); err == nil {
			t.Errorf("accepted %s", block)
		}
	}
	request := mustTranslate(t, `[{"role":"user","content":[`+imageBlock("bm90IGFuIGltYWdl")+`]},{"role":"user","content":"Go on"}]`, "")
	if !strings.Contains(request.Payload.Conversation.Current.User.Content, "could not be read") {
		t.Fatal("an old unreadable image must be described")
	}
	request = mustTranslate(t, `[{"role":"user","content":[{"type":"document","title":"a.txt","source":{"type":"text","data":"Total 4711"}}]}]`, "")
	if text := request.Payload.Conversation.Current.User.Content; !strings.Contains(text, "4711") || !strings.Contains(text, "a.txt") {
		t.Fatalf("document lost: %q", text)
	}
}

func TestEffortOnlyWhereSupported(t *testing.T) {
	body := []byte(`{"messages":[{"role":"user","content":"Hi"}],"output_config":{"effort":"xhigh"},"thinking":{"type":"adaptive"}}`)
	for model, want := range map[string]string{"claude-opus-5": "xhigh", "claude-opus-4.6": "max", "glm-5": ""} {
		request, err := Translate(body, model)
		if err != nil {
			t.Fatal(err)
		}
		got := ""
		if output, ok := request.Payload.ModelFields["output_config"].(object); ok {
			got = output["effort"].(string)
		}
		if got != want {
			t.Errorf("%s: effort %q, want %q", model, got, want)
		}
	}
}

func TestTrimKeepsRequestValid(t *testing.T) {
	var messages []string
	for range 60 {
		messages = append(messages, `{"role":"user","content":"`+strings.Repeat("q", 9_000)+`"}`, `{"role":"assistant","content":"`+strings.Repeat("a", 9_000)+`"}`)
	}
	list := "[" + strings.Join(messages, ",") + "," + strings.TrimPrefix(toolTurn(`{"type":"text","text":"`+strings.Repeat("o", 50_000)+`"}`), "[")
	request := mustTranslate(t, list, `,"system":"Rules"`)
	before := len(request.Payload.Conversation.History)
	for _, limit := range []int{400_000, 20_000} {
		trimmed := Trim(request.Payload, request.SystemPrompt, limit)
		if trimmed.Size() > limit {
			t.Fatalf("%d bytes left, limit %d", trimmed.Size(), limit)
		}
		history := trimmed.Conversation.History
		if len(history) < 2 || history[0].User == nil || !strings.HasPrefix(history[0].User.Content, "Rules\n\n") {
			t.Fatal("the history must open with the system prompt")
		}
		if len(history[len(history)-1].Assistant.ToolUses) != 1 {
			t.Fatal("the active tool call was dropped")
		}
	}
	if len(request.Payload.Conversation.History) != before || strings.HasPrefix(request.Payload.Conversation.Current.User.Content, "Rules") {
		t.Fatal("trimming changed the original request")
	}
}

func frameBytes(event, payload string) []byte {
	header := append([]byte{9}, ":ignored-"[:9]...)
	header = append(header, 3, 0, 7)
	header = append(header, 11)
	header = append(header, ":event-type"...)
	header = append(header, 7, 0, byte(len(event)))
	header = append(header, event...)
	total := 16 + len(header) + len(payload)
	out := binary.BigEndian.AppendUint32(nil, uint32(total))
	out = binary.BigEndian.AppendUint32(out, uint32(len(header)))
	out = append(out, 0, 0, 0, 0)
	out = append(append(out, header...), payload...)
	return append(out, 0, 0, 0, 0)
}

func TestReadFrame(t *testing.T) {
	data := frameBytes("assistantResponseEvent", `{"content":"Hi"}`)
	reader := bytes.NewReader(append(data, data[:20]...))
	frame, err := ReadFrame(reader)
	if err != nil || frame.Event != "assistantResponseEvent" || frame.Payload["content"] != "Hi" {
		t.Fatalf("%+v %v", frame, err)
	}
	if _, err = ReadFrame(reader); !errors.Is(err, errTruncated) {
		t.Fatalf("truncation not reported: %v", err)
	}
	if _, err = ReadFrame(bytes.NewReader(nil)); !errors.Is(err, io.EOF) {
		t.Fatalf("clean end not reported: %v", err)
	}
	if _, err = ReadFrame(bytes.NewReader(make([]byte, 40))); !errors.Is(err, errMalformed) {
		t.Fatalf("malformed frame accepted: %v", err)
	}
}

func FuzzReadFrame(f *testing.F) {
	f.Add(frameBytes("toolUseEvent", `{"toolUseId":"a"}`))
	f.Fuzz(func(t *testing.T, data []byte) {
		if len(data) >= 4 {
			data[0], data[1] = 0, 0
		}
		_, _ = ReadFrame(bytes.NewReader(data))
	})
}

func collect(t *testing.T, request *Request, chunks ...string) (string, *Reply) {
	t.Helper()
	reply, output := NewReply(request, 1), ""
	for _, chunk := range chunks {
		if reply.LimitReached() {
			break
		}
		visible, err := reply.Add(Frame{Event: "assistantResponseEvent", Payload: object{"content": chunk}})
		if err != nil {
			t.Fatal(err)
		}
		output += visible
	}
	rest, err := reply.Finish()
	if err != nil {
		t.Fatal(err)
	}
	return output + rest, reply
}

func TestStopSequencesAndMaxTokens(t *testing.T) {
	output, reply := collect(t, &Request{StopSequences: []string{"STOP", "##"}}, "one S", "TO", "P two")
	if output != "one " || reply.StopReason() != "stop_sequence" || reply.StopSequence != "STOP" {
		t.Fatalf("%q %s", output, reply.StopReason())
	}
	output, reply = collect(t, &Request{StopSequences: []string{"STOP"}}, "half a ST", "ORY, ST")
	if output != "half a STORY, ST" || reply.StopReason() != "end_turn" {
		t.Fatalf("%q %s", output, reply.StopReason())
	}
	output, reply = collect(t, &Request{MaxTokens: 2}, "abcdef", "ghijkl", "more")
	if output != "abcdefghij" || reply.StopReason() != "max_tokens" {
		t.Fatalf("%q %s", output, reply.StopReason())
	}
}

func TestIncompleteToolCallIsRefused(t *testing.T) {
	reply := NewReply(&Request{}, 1)
	_, _ = reply.Add(Frame{Event: "toolUseEvent", Payload: object{"toolUseId": "a", "name": "Bash", "input": `{"command":"ls"}`}})
	if _, err := reply.Finish(); err == nil {
		t.Fatal("a tool call without its end was released")
	}
	_, _ = reply.Add(Frame{Event: "toolUseEvent", Payload: object{"toolUseId": "a", "stop": true}})
	if _, err := reply.Finish(); err != nil || reply.StopReason() != "tool_use" {
		t.Fatal(err)
	}
}

func TestReportedUsageWins(t *testing.T) {
	reply := NewReply(&Request{}, 99)
	_, _ = reply.Add(Frame{Event: "assistantResponseEvent", Payload: object{"content": "Hi"}})
	var payload object
	_ = json.Unmarshal([]byte(`{"tokenUsage":{"inputTokens":100,"outputTokens":7,"cacheReadInputTokens":60}}`), &payload)
	_, _ = reply.Add(Frame{Event: "metadataEvent", Payload: payload})
	if _, err := reply.Finish(); err != nil || reply.Usage != (Usage{Input: 40, Output: 7, CacheRead: 60}) {
		t.Fatalf("%v %+v", err, reply.Usage)
	}
}

func TestErrorsAreReadable(t *testing.T) {
	for _, tc := range []struct {
		status int
		raw    string
		want   int
	}{
		{400, `{"reason":"INVALID_MODEL_ID"}`, 400}, {429, `{"reason":"MONTHLY_REQUEST_COUNT"}`, 402},
		{403, `{"message":"x"}`, 403}, {500, "InternalServerException: {}", 500}, {400, `{"reason":"CONTENT_LENGTH_EXCEEDS_THRESHOLD"}`, 400},
	} {
		status, message := (&Error{Status: tc.status, Message: tc.raw}).Public()
		if status != tc.want || strings.Contains(message, "Exception") || strings.Contains(message, "THRESHOLD") {
			t.Errorf("%s: %d %s", tc.raw, status, message)
		}
	}
}
