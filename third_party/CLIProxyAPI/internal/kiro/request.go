// Package kiro translates between the Anthropic Messages API and Kiro's CodeWhisperer API.
package kiro

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"

	"github.com/google/uuid"
)

const (
	ModelPrefix     = "kiro/"
	MaxRequestBytes = 900_000
	tokensPerImage  = 1_600

	// BridgeAPIKey marks the claude-api-key entry the Mac app writes to answer Kiro itself.
	BridgeAPIKey = "viberouter-kiro"
)

type object = map[string]any

type ToolUse struct {
	ID    string `json:"toolUseId"`
	Name  string `json:"name"`
	Input any    `json:"input"`
}

type TextBlock struct {
	Text string `json:"text"`
}

type ToolResult struct {
	ID      string      `json:"toolUseId"`
	Status  string      `json:"status"`
	Content []TextBlock `json:"content"`
}

type ImageSource struct {
	Bytes string `json:"bytes"`
}

type Image struct {
	Format string      `json:"format"`
	Source ImageSource `json:"source"`
}

type ToolSpec struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	InputSchema struct {
		JSON any `json:"json"`
	} `json:"inputSchema"`
}

type Tool struct {
	Spec ToolSpec `json:"toolSpecification"`
}

type MessageContext struct {
	Tools       []Tool       `json:"tools,omitempty"`
	ToolResults []ToolResult `json:"toolResults,omitempty"`
}

type UserMessage struct {
	Content string          `json:"content"`
	ModelID string          `json:"modelId"`
	Origin  string          `json:"origin"`
	Context *MessageContext `json:"userInputMessageContext,omitempty"`
	Images  []Image         `json:"images,omitempty"`
}

type AssistantMessage struct {
	Content  string    `json:"content"`
	ToolUses []ToolUse `json:"toolUses,omitempty"`
}

type Entry struct {
	User      *UserMessage      `json:"userInputMessage,omitempty"`
	Assistant *AssistantMessage `json:"assistantResponseMessage,omitempty"`
}

type Conversation struct {
	Trigger string  `json:"chatTriggerType"`
	ID      string  `json:"conversationId"`
	Current Entry   `json:"currentMessage"`
	History []Entry `json:"history"`
}

type Payload struct {
	Conversation Conversation `json:"conversationState"`
	ModelFields  object       `json:"additionalModelRequestFields,omitempty"`
	ProfileArn   string       `json:"profileArn,omitempty"`
}

type Request struct {
	Payload       Payload
	SystemPrompt  string
	MaxTokens     int
	StopSequences []string
}

type turn struct {
	role    string
	text    string
	uses    []ToolUse
	results []ToolResult
	images  []Image
}

// UpstreamModel returns Kiro's own id for a "kiro/<id>" model name.
func UpstreamModel(model string) (string, bool) {
	id, found := strings.CutPrefix(strings.TrimSpace(model), ModelPrefix)
	if !found || id == "" || len(id) > 80 {
		return "", false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '.' || r == '_' || r == '-') {
			return "", false
		}
	}
	return id, true
}

// Marshal encodes without HTML escaping, which would inflate code-heavy prompts.
func Marshal(value any) ([]byte, error) {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return nil, err
	}
	return bytes.TrimRight(buffer.Bytes(), "\n"), nil
}

func size(value any) int {
	data, err := Marshal(value)
	if err != nil {
		return 0
	}
	return len(data)
}

// Translate converts an Anthropic Messages body into a Kiro request for model.
func Translate(body []byte, model string) (*Request, error) {
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.UseNumber()
	var root object
	if err := decoder.Decode(&root); err != nil {
		return nil, fmt.Errorf("the request is not valid JSON: %w", err)
	}
	messages := objects(root["messages"])
	if len(messages) == 0 {
		return nil, errors.New("the request has no messages")
	}

	tools, instruction, err := toolChoice(root["tool_choice"], toolSpecs(root["tools"]))
	if err != nil {
		return nil, err
	}

	images, newest := 0, -1
	for i, message := range messages {
		images += countImages(message["content"])
		if text(message["role"]) == "user" {
			newest = i
		}
	}
	imageBudget := min(180_000, 450_000/max(1, images))

	var turns []turn
	for i, message := range messages {
		t, ok, errTurn := newTurn(message, imageBudget, i == newest)
		if errTurn != nil {
			return nil, errTurn
		}
		if ok {
			turns = append(turns, t)
		}
	}

	system := joinText(root["system"])
	if system != "" {
		for i := range turns {
			if turns[i].role == "user" {
				turns[i].text = system + "\n\n" + turns[i].text
				break
			}
		}
	}

	merged := mergeTurns(turns)
	if len(merged) == 0 {
		return nil, errors.New("the request has no usable messages")
	}
	currentIndex := len(merged) - 1
	for i := len(merged) - 1; i >= 0; i-- {
		if merged[i].role == "user" {
			currentIndex = i
			break
		}
	}
	current := merged[currentIndex]
	if instruction != "" {
		current.text = joinNonEmpty("\n\n", current.text, instruction)
	}

	history := repairHistory(merged[:currentIndex], current.results)
	if len(current.results) > 0 {
		if len(history) == 0 {
			current.results = nil
		} else {
			coverResults(&history[len(history)-1], current.results)
		}
	}
	flattenTools(history, len(current.results) > 0)

	advertised := map[string]bool{}
	for _, tool := range tools {
		advertised[tool.Spec.Name] = true
	}
	var missing []string
	for _, t := range history {
		for _, use := range t.uses {
			if !advertised[use.Name] {
				advertised[use.Name] = true
				missing = append(missing, use.Name)
			}
		}
	}
	sort.Strings(missing)
	for _, name := range missing {
		tools = append(tools, newTool(name, "Tool", nil))
	}

	entries := make([]Entry, 0, len(history))
	for _, t := range history {
		if t.role == "user" {
			entries = append(entries, Entry{User: userMessage(t, model, nil)})
		} else {
			entries = append(entries, Entry{Assistant: &AssistantMessage{Content: t.text, ToolUses: t.uses}})
		}
	}

	request := &Request{
		Payload: Payload{
			Conversation: Conversation{
				Trigger: "MANUAL",
				ID:      uuid.NewString(),
				Current: Entry{User: userMessage(current, model, tools)},
				History: entries,
			},
			ModelFields: modelFields(root, model),
		},
		SystemPrompt: system,
	}
	if limit, ok := root["max_tokens"].(json.Number); ok {
		if value, errInt := limit.Int64(); errInt == nil && value > 0 {
			request.MaxTokens = int(value)
		}
	}
	stops, _ := root["stop_sequences"].([]any)
	for _, stop := range stops {
		if value := text(stop); value != "" {
			request.StopSequences = append(request.StopSequences, value)
		}
	}
	return request, nil
}

// EstimatedInputTokens counts the whole local conversation, so clients compact in time.
func (r *Request) EstimatedInputTokens() int {
	images, imageBytes := 0, 0
	count := func(entry Entry) {
		if entry.User == nil {
			return
		}
		for _, image := range entry.User.Images {
			images++
			imageBytes += len(image.Source.Bytes)
		}
	}
	for _, entry := range r.Payload.Conversation.History {
		count(entry)
	}
	count(r.Payload.Conversation.Current)
	return max(1, (size(r.Payload)-imageBytes)/4) + images*tokensPerImage
}

func newTurn(message object, imageBudget int, newest bool) (turn, bool, error) {
	t := turn{role: text(message["role"])}
	switch t.role {
	case "user", "assistant":
	case "system", "developer":
		instruction := joinText(message["content"])
		return turn{role: "user", text: "[System instruction]\n" + instruction}, instruction != "", nil
	default:
		return t, false, nil
	}
	if plain, ok := message["content"].(string); ok {
		t.text = plain
		return t, t.role == "user" || plain != "", nil
	}

	paragraph := func(value string) { t.text = joinNonEmpty("\n\n", t.text, value) }
	leaveOut := func(kind string, err error) error {
		if newest {
			return err
		}
		paragraph("[An earlier " + kind + " could not be read and was left out.]")
		return nil
	}
	for _, block := range objects(message["content"]) {
		var err error
		switch kind := text(block["type"]); kind {
		case "text":
			t.text += text(block["text"])
		case "image":
			image, errImage := translateImage(block, imageBudget)
			if errImage != nil {
				err = leaveOut("image", errImage)
			} else {
				t.images = append(t.images, image)
			}
		case "document":
			document, errDocument := documentText(block)
			if errDocument != nil {
				err = leaveOut("document", errDocument)
			} else {
				paragraph(document)
			}
		case "search_result":
			paragraph(searchResultText(block))
		case "tool_use":
			id, name := text(block["id"]), text(block["name"])
			if id != "" && name != "" {
				input, ok := block["input"].(object)
				if !ok {
					input = object{}
				}
				t.uses = append(t.uses, ToolUse{ID: id, Name: name, Input: input})
			}
		case "tool_result":
			id := text(block["tool_use_id"])
			if id == "" {
				continue
			}
			output, images := toolResultText(block["content"], imageBudget)
			t.images = append(t.images, images...)
			status := "success"
			if failed, _ := block["is_error"].(bool); failed {
				status = "error"
			}
			t.results = append(t.results, ToolResult{ID: id, Status: status, Content: []TextBlock{{Text: output}}})
		default:
			if t.role == "user" {
				err = leaveOut("attachment", fmt.Errorf("Kiro cannot read this attachment (%s). Remove it and send the message again.", kind))
			}
		}
		if err != nil {
			return t, false, err
		}
	}
	return t, t.role == "user" || t.text != "" || len(t.uses) > 0, nil
}

func mergeTurns(turns []turn) []turn {
	var merged []turn
	for _, t := range turns {
		if len(merged) == 0 || merged[len(merged)-1].role != t.role {
			merged = append(merged, t)
			continue
		}
		last := &merged[len(merged)-1]
		last.text = joinNonEmpty("\n\n", last.text, t.text)
		last.uses = append(last.uses[:len(last.uses):len(last.uses)], t.uses...)
		last.results = append(last.results[:len(last.results):len(last.results)], t.results...)
		last.images = append(last.images[:len(last.images):len(last.images)], t.images...)
	}
	return merged
}

// repairHistory enforces what Kiro validates: a plain user turn first, and every tool call
// paired with a result in the next user turn.
func repairHistory(turns []turn, currentResults []ToolResult) []turn {
	entries := append([]turn(nil), turns...)
	for len(entries) > 0 {
		first := &entries[0]
		if first.role == "user" && (len(first.results) == 0 || first.text != "") {
			first.results = nil
			break
		}
		entries = entries[1:]
	}
	for i := range entries {
		if entries[i].role == "assistant" {
			following := currentResults
			if i+1 < len(entries) {
				following = entries[i+1].results
			}
			answered := resultIDs(following)
			var kept []ToolUse
			for _, use := range entries[i].uses {
				if answered[use.ID] {
					kept = append(kept, use)
				}
			}
			entries[i].uses = kept
		} else if i > 0 {
			coverResults(&entries[i-1], entries[i].results)
		}
	}
	return entries
}

func resultIDs(results []ToolResult) map[string]bool {
	ids := make(map[string]bool, len(results))
	for _, result := range results {
		ids[result.ID] = true
	}
	return ids
}

func coverResults(assistant *turn, results []ToolResult) {
	paired := map[string]bool{}
	for _, use := range assistant.uses {
		paired[use.ID] = true
	}
	for _, result := range results {
		if paired[result.ID] {
			continue
		}
		if assistant.text == "" {
			assistant.text = "Tool calls were made."
		}
		assistant.uses = append(assistant.uses, ToolUse{ID: result.ID, Name: "unknown_tool", Input: object{}})
	}
}

// flattenTools renders old tool calls as text, because Kiro may cut its own window between a
// call and its result and then reject the request.
func flattenTools(history []turn, keepLast bool) {
	names := map[string]string{}
	for _, t := range history {
		for _, use := range t.uses {
			if names[use.ID] == "" {
				names[use.ID] = use.Name
			}
		}
	}
	for i := range history {
		parts := []string{history[i].text}
		if !(keepLast && i == len(history)-1) {
			for _, use := range history[i].uses {
				arguments, _ := Marshal(use.Input)
				parts = append(parts, fmt.Sprintf("[Called %s: %s]", use.Name, arguments))
			}
			history[i].uses = nil
		}
		for _, result := range history[i].results {
			name := names[result.ID]
			if name == "" {
				name = "tool"
			}
			parts = append(parts, fmt.Sprintf("[%s result: %s]", name, resultText(result)))
		}
		history[i].results = nil
		history[i].text = joinNonEmpty("\n", parts...)
	}
}

func resultText(result ToolResult) string {
	parts := make([]string, 0, len(result.Content))
	for _, content := range result.Content {
		parts = append(parts, content.Text)
	}
	return strings.Join(parts, "\n")
}

func userMessage(t turn, model string, tools []Tool) *UserMessage {
	message := &UserMessage{Content: t.text, ModelID: model, Origin: "AI_EDITOR", Images: t.images}
	if message.Content == "" {
		message.Content = " "
	}
	if len(tools) > 0 || len(t.results) > 0 {
		message.Context = &MessageContext{Tools: tools, ToolResults: t.results}
	}
	return message
}

func newTool(name, description string, schema any) Tool {
	if schema == nil {
		schema = object{"type": "object", "properties": object{}}
	}
	tool := Tool{Spec: ToolSpec{Name: name, Description: description}}
	tool.Spec.InputSchema.JSON = schema
	return tool
}

func toolSpecs(raw any) []Tool {
	var tools []Tool
	for _, tool := range objects(raw) {
		name := text(tool["name"])
		if name == "" {
			continue
		}
		description := text(tool["description"])
		if description == "" {
			description = name
		}
		var schema any
		if value, ok := tool["input_schema"].(object); ok {
			schema = value
		}
		tools = append(tools, newTool(name, description, schema))
	}
	return tools
}

func toolChoice(raw any, tools []Tool) ([]Tool, string, error) {
	choice, ok := raw.(object)
	if !ok {
		return tools, "", nil
	}
	single := ""
	if disabled, _ := choice["disable_parallel_tool_use"].(bool); disabled && len(tools) > 0 {
		single = "Call at most one tool."
	}
	switch text(choice["type"]) {
	case "none":
		return nil, "", nil
	case "any":
		if len(tools) == 0 {
			return nil, "", errors.New("This request requires a tool call but lists no tools.")
		}
		return tools, joinNonEmpty(" ", "You must answer by calling one of the available tools.", single), nil
	case "tool":
		name := text(choice["name"])
		for _, tool := range tools {
			if tool.Spec.Name == name {
				return []Tool{tool}, joinNonEmpty(" ", fmt.Sprintf("You must answer by calling the tool %q.", name), single), nil
			}
		}
		return nil, "", fmt.Errorf("This request requires the tool %q but does not list it.", name)
	}
	return tools, single, nil
}

func modelFields(root object, model string) object {
	if !AcceptsEffort(model) {
		return nil
	}
	fields := object{}
	if output, ok := root["output_config"].(object); ok {
		if effort := clampEffort(text(output["effort"]), model); effort != "" {
			fields["output_config"] = object{"effort": effort}
		}
	}
	if thinking, ok := root["thinking"].(object); ok && strings.EqualFold(text(thinking["type"]), "adaptive") {
		block := object{"type": "adaptive"}
		if display := strings.ToLower(text(thinking["display"])); display == "summarized" || display == "omitted" {
			block["display"] = display
		}
		fields["thinking"] = block
	}
	return fields
}

func AcceptsEffort(model string) bool {
	id := strings.ReplaceAll(strings.ToLower(model), ".", "-")
	for _, family := range []string{"opus-5", "opus-4-8", "opus-4-7", "opus-4-6", "sonnet-5", "sonnet-4-6"} {
		if strings.Contains(id, family) {
			return true
		}
	}
	return false
}

func clampEffort(raw, model string) string {
	effort := strings.ToLower(strings.TrimSpace(raw))
	switch effort {
	case "low", "medium", "high", "max":
		return effort
	case "xhigh", "x-high", "extra-high", "extrahigh":
		id := strings.ReplaceAll(strings.ToLower(model), ".", "-")
		if strings.Contains(id, "opus-4-6") || strings.Contains(id, "sonnet-4-6") {
			return "max"
		}
		return "xhigh"
	}
	return ""
}

// Trim drops the oldest exchanges until the payload fits, carrying the system prompt forward.
func Trim(payload Payload, systemPrompt string, maxBytes int) Payload {
	total := size(payload)
	if total <= maxBytes || payload.Conversation.Current.User == nil {
		return payload
	}
	history := payload.Conversation.History
	current := *payload.Conversation.Current.User
	minimum := 0
	if current.Context != nil && len(current.Context.ToolResults) > 0 {
		minimum = 2
	}
	prefix := ""
	if systemPrompt != "" {
		prefix = systemPrompt + "\n\n"
	}
	prefixBytes := size(prefix) - 2

	sizes := make([]int, len(history))
	kept := max(0, len(history)-1)
	for i := range history {
		sizes[i] = size(history[i])
		kept += sizes[i]
	}
	other, removed, bytesNow := total-kept, 0, total
	for bytesNow > maxBytes && len(history)-removed > minimum && len(history)-removed >= 2 {
		kept -= sizes[removed] + sizes[removed+1] + 2
		removed += 2
		if removed == len(history) {
			bytesNow = other + prefixBytes
		} else {
			bytesNow = other + kept - sizes[removed] + size(openingEntry(history[removed])) + prefixBytes
		}
	}
	if removed > 0 {
		if removed < len(history) {
			first := openingEntry(history[removed])
			first.User.Content = prefix + first.User.Content
			payload.Conversation.History = append([]Entry{first}, history[removed+1:]...)
		} else {
			payload.Conversation.History = []Entry{}
			current.Content = prefix + current.Content
		}
	}

	if payload.Conversation.Current = (Entry{User: &current}); size(payload) > maxBytes && minimum > 0 {
		messageContext := *current.Context
		limit := max(2_000, maxBytes/max(4, len(messageContext.ToolResults)*4))
		results := make([]ToolResult, len(messageContext.ToolResults))
		for i, result := range messageContext.ToolResults {
			content := make([]TextBlock, len(result.Content))
			for j, block := range result.Content {
				content[j] = TextBlock{Text: shorten(block.Text, limit)}
			}
			result.Content = content
			results[i] = result
		}
		messageContext.ToolResults = results
		current.Context = &messageContext
	}
	return payload
}

func openingEntry(entry Entry) Entry {
	user := UserMessage{}
	if entry.User != nil {
		user = *entry.User
	}
	user.Context = nil
	if user.Content = strings.TrimSpace(user.Content); user.Content == "" {
		user.Content = "Earlier tool output was omitted."
	}
	return Entry{User: &user}
}

func shorten(value string, limit int) string {
	if len(value) <= limit {
		return value
	}
	head := limit * 3 / 4
	return strings.ToValidUTF8(value[:head], "") + "\n[Part of this output omitted]\n" +
		strings.ToValidUTF8(value[len(value)-(limit-head):], "")
}

// Size is the number of bytes the payload takes on the wire.
func (p Payload) Size() int { return size(p) }

func text(value any) string {
	result, _ := value.(string)
	return result
}

func objects(value any) []object {
	list, _ := value.([]any)
	result := make([]object, 0, len(list))
	for _, item := range list {
		if entry, ok := item.(object); ok {
			result = append(result, entry)
		}
	}
	return result
}

func joinText(raw any) string {
	if plain, ok := raw.(string); ok {
		return plain
	}
	var parts []string
	for _, block := range objects(raw) {
		if value, ok := block["text"].(string); ok {
			parts = append(parts, value)
		}
	}
	return strings.Join(parts, "\n\n")
}

func joinNonEmpty(separator string, parts ...string) string {
	kept := make([]string, 0, len(parts))
	for _, part := range parts {
		if part != "" {
			kept = append(kept, part)
		}
	}
	return strings.Join(kept, separator)
}
