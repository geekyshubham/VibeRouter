package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeTestConfig(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "config.yaml")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write config: %v", err)
	}
	return path
}

func TestSaveConfigPreserveCommentsSyncsRoutingPolicy(t *testing.T) {
	path := writeTestConfig(t, `# proxy config
routing:
  strategy: "fill-first"
  model-priority:
    - claude-haiku-4-5-20251001
  disabled-models:
    - gemini-3-flash
  model-failover: true
api-keys: []
`)
	save := func(cfg *Config) (*Config, string) {
		t.Helper()
		if err := SaveConfigPreserveComments(path, cfg); err != nil {
			t.Fatalf("save: %v", err)
		}
		saved, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		reloaded, err := LoadConfig(path)
		if err != nil {
			t.Fatalf("reload: %v", err)
		}
		return reloaded, string(saved)
	}

	// A file from before the fallback chain was removed still loads, and loses its settings.
	cfg, err := LoadConfig(path)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	cfg, saved := save(cfg)
	for _, gone := range []string{"model-priority", "claude-haiku", "model-failover"} {
		if strings.Contains(saved, gone) {
			t.Errorf("%s is still in the file:\n%s", gone, saved)
		}
	}
	if len(cfg.Routing.DisabledModels) != 1 || cfg.Routing.DisabledModels[0] != "gemini-3-flash" {
		t.Fatalf("disabled-models must survive unrelated saves, got %v", cfg.Routing.DisabledModels)
	}

	cfg.Routing.DisabledModels = nil
	cfg, saved = save(cfg)
	if len(cfg.Routing.DisabledModels) != 0 {
		t.Fatalf("cleared disabled-models must persist, got %v", cfg.Routing.DisabledModels)
	}
	if !strings.Contains(saved, "# proxy config") || !strings.Contains(saved, `strategy: "fill-first"`) {
		t.Fatalf("comments/strategy must be preserved:\n%s", saved)
	}
}
