package executor

import (
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/runtime/executor/helps"
)

func TestVertexStreamUsageComesFromTheLastEvent(t *testing.T) {
	first := []byte(`data: {"candidates":[{"content":{"parts":[{"text":"a"}]}}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":1,"totalTokenCount":11}}`)
	last := []byte(`data: {"candidates":[{"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":250,"totalTokenCount":260}}`)
	if detail, ok := helps.ParseGeminiStreamUsage(helps.FilterSSEUsageMetadata(first)); ok {
		t.Fatalf("an unfinished event was counted: %+v", detail)
	}
	detail, ok := helps.ParseGeminiStreamUsage(helps.FilterSSEUsageMetadata(last))
	if !ok || detail.OutputTokens != 250 {
		t.Fatalf("the last event gave %+v, %v", detail, ok)
	}
}
