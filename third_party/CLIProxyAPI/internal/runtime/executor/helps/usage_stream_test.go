package helps

import (
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/usage"
)

// Only message_start says that a cache entry lives for an hour and that the fast mode ran, and
// only message_delta has the final counts. Both change the price.
func TestClaudeStreamUsageJoinsStartAndEnd(t *testing.T) {
	r := &UsageReporter{}
	var published []usage.Detail
	for _, line := range []string{
		`event: message_start`,
		`data: {"type":"message_start","message":{"usage":{"input_tokens":12,"cache_creation_input_tokens":900,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":800},"output_tokens":1,"speed":"fast"}}}`,
		`data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"hello"}}`,
		`data: {"type":"message_delta","delta":{},"usage":{"input_tokens":12,"cache_creation_input_tokens":900,"cache_read_input_tokens":5000,"output_tokens":40}}`,
	} {
		detail, ok := ParseClaudeStreamUsage([]byte(line))
		if ok && !r.holdStreamStart(&detail) {
			published = append(published, detail)
		}
	}
	want := usage.Detail{
		InputTokens: 12, OutputTokens: 40, CachedTokens: 5000, CacheReadTokens: 5000, CacheCreationTokens: 900, TotalTokens: 5952,
		CacheCreation1hTokens: 800, Speed: "fast",
	}
	if len(published) != 1 || published[0] != want {
		t.Fatalf("published %+v, want one %+v", published, want)
	}
}

func TestClaudeUsageWithoutStreaming(t *testing.T) {
	got := ParseClaudeUsage([]byte(`{"usage":{"input_tokens":3,"output_tokens":4,"cache_creation_input_tokens":10,"cache_creation":{"ephemeral_1h_input_tokens":10},"speed":"standard"}}`))
	if got.CacheCreation1hTokens != 10 || got.Speed != "standard" || got.InputTokens != 3 {
		t.Fatalf("usage = %+v", got)
	}
}

func TestOpenAIUsageCountsCacheWrites(t *testing.T) {
	for _, data := range []string{
		`{"usage":{"input_tokens":12000,"input_tokens_details":{"cached_tokens":4000,"cache_write_tokens":7000},"output_tokens":5}}`,
		`{"usage":{"prompt_tokens":12000,"prompt_tokens_details":{"cached_tokens":4000,"cache_write_tokens":7000},"completion_tokens":5}}`,
	} {
		if got := ParseOpenAIUsage([]byte(data)); got.CachedTokens != 4000 || got.CacheCreationTokens != 7000 || got.InputTokens != 12000 {
			t.Errorf("usage = %+v", got)
		}
	}
}

func TestGeminiUsageSplitsImagesFromText(t *testing.T) {
	body := `{"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":1300,"totalTokenCount":1310,
		"candidatesTokensDetails":[{"modality":"TEXT","tokenCount":10},{"modality":"IMAGE","tokenCount":1290}]}}`
	wrapped := `{"response":` + body + `}`
	for name, detail := range map[string]usage.Detail{"Gemini": ParseGeminiUsage([]byte(body)), "Antigravity": ParseAntigravityUsage([]byte(wrapped))} {
		if detail.ImageOutputTokens == nil || *detail.ImageOutputTokens != 1290 || detail.OutputTokens != 1300 {
			t.Errorf("%s = %+v", name, detail)
		}
	}
	if got := ParseGeminiUsage([]byte(`{"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":1300}}`)); got.ImageOutputTokens != nil {
		t.Errorf("a split that was not reported = %d", *got.ImageOutputTokens)
	}
}
