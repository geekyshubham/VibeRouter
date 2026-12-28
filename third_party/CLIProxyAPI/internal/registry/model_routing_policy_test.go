package registry

import (
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/modelpolicy"
)

func withDisabled(t *testing.T, disabled ...string) {
	t.Helper()
	modelpolicy.Sync(disabled)
	t.Cleanup(func() { modelpolicy.Sync(nil) })
}

func TestAvailableModelsExcludeDisabled(t *testing.T) {
	withDisabled(t, "m-off")
	r := newTestModelRegistry()
	r.RegisterClient("client-1", "openai", []*ModelInfo{
		{ID: "m-on", OwnedBy: "openai"},
		{ID: "m-off", OwnedBy: "openai"},
	})
	r.InvalidateAvailableModelsCache()

	models := r.GetAvailableModels("openai")
	ids := make([]string, 0, len(models))
	for _, m := range models {
		if id, ok := m["id"].(string); ok {
			ids = append(ids, id)
		}
	}
	if len(ids) != 1 || ids[0] != "m-on" {
		t.Fatalf("expected only m-on, got %v", ids)
	}

	byProvider := r.GetAvailableModelsByProvider("openai")
	if len(byProvider) != 1 || byProvider[0].ID != "m-on" {
		t.Fatalf("by-provider listing must skip disabled models, got %+v", byProvider)
	}
}

func TestModelsAreListedByName(t *testing.T) {
	withDisabled(t, "m3")
	r := newTestModelRegistry()
	r.RegisterClient("client-1", "openai", []*ModelInfo{
		{ID: "m3", OwnedBy: "openai"},
		{ID: "m2", OwnedBy: "openai"},
		{ID: "m1", OwnedBy: "openai"},
	})

	models := r.GetAvailableModels("openai")
	if len(models) != 2 || models[0]["id"] != "m1" || models[1]["id"] != "m2" {
		t.Fatalf("listing = %v", models)
	}
	catalog := r.ModelCatalog()
	if len(catalog) != 3 || catalog[0].ID != "m1" || catalog[2].ID != "m3" {
		t.Fatalf("catalog = %+v", catalog)
	}
	if catalog[0].Disabled || !catalog[2].Disabled {
		t.Fatalf("only m3 is off: %+v", catalog)
	}
}

func TestInvalidateCacheRefreshesListings(t *testing.T) {
	withDisabled(t)
	r := newTestModelRegistry()
	r.RegisterClient("client-1", "openai", []*ModelInfo{{ID: "m1", OwnedBy: "openai"}})

	if models := r.GetAvailableModels("openai"); len(models) != 1 {
		t.Fatalf("expected m1 listed, got %d", len(models))
	}

	withDisabled(t, "m1")
	r.InvalidateAvailableModelsCache()

	if models := r.GetAvailableModels("openai"); len(models) != 0 {
		t.Fatalf("expected m1 hidden after disable, got %d", len(models))
	}
}
