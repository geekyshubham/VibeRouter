package registry

import "github.com/router-for-me/CLIProxyAPI/v7/internal/kiro"

var kiroModels = []struct{ id, name string }{
	{"auto", "Auto"},
	{"claude-sonnet-5.6", "Claude Sonnet 5.6"},
	{"claude-opus-5.5", "Claude Opus 5.5"},
	{"claude-sonnet-5.5", "Claude Sonnet 5.5"},
	{"claude-haiku-5.5", "Claude Haiku 5.5"},
	{"claude-opus-5", "Claude Opus 5"},
	{"claude-sonnet-5", "Claude Sonnet 5"},
	{"claude-opus-4.8", "Claude Opus 4.8"},
	{"gpt-5.6-sol", "GPT 5.6 Sol"},
	{"gpt-5.6-terra", "GPT 5.6 Terra"},
	{"gpt-5.6-luna", "GPT 5.6 Luna"},
	{"grok-4.7", "Grok 4.7"},
	{"claude-opus-4.7", "Claude Opus 4.7"},
	{"claude-opus-4.6", "Claude Opus 4.6"},
	{"claude-sonnet-4.6", "Claude Sonnet 4.6"},
	{"claude-opus-4.5", "Claude Opus 4.5"},
	{"claude-sonnet-4.5", "Claude Sonnet 4.5"},
	{"claude-haiku-4.5", "Claude Haiku 4.5"},
	{"deepseek-3.2", "DeepSeek 3.2"},
	{"minimax-m2.5", "MiniMax M2.5"},
	{"minimax-m2.1", "MiniMax M2.1"},
	{"glm-5", "GLM-5"},
	{"qwen3-coder-next", "Qwen3 Coder Next"},
}

// GetKiroModels returns the models Kiro subscriptions offer.
func GetKiroModels() []*ModelInfo {
	models := make([]*ModelInfo, 0, len(kiroModels))
	for _, model := range kiroModels {
		id := kiro.ModelPrefix + model.id
		models = append(models, &ModelInfo{
			ID: id, Object: "model", OwnedBy: "kiro", Type: "kiro", Name: id,
			DisplayName: "[VibeRouter] [Kiro] " + model.name, Description: model.name + " through Kiro",
		})
	}
	return models
}
