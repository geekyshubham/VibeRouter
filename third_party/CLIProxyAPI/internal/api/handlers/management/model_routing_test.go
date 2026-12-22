package management

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/modelpolicy"
	"github.com/router-for-me/CLIProxyAPI/v7/internal/registry"
	coreauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

func TestDisabledModelKeepsItsPlaceAndIsSkipped(t *testing.T) {
	t.Cleanup(func() { modelpolicy.Set(nil) })
	cfg := &config.Config{}
	cfg.Routing.ModelPriority = []string{"one", "two", "three"}
	cfg.Routing.DisabledModels = []string{"other"}
	h := newKeyHandler(t, cfg)

	call(t, h.PatchDisabledModels, http.MethodPatch, "", `{"model":"TWO","disabled":true}`)
	if !slices.Equal(cfg.Routing.ModelPriority, []string{"one", "two", "three"}) || !slices.Equal(cfg.Routing.DisabledModels, []string{"other", "TWO"}) {
		t.Fatalf("routing = %+v", cfg.Routing)
	}
	if got := modelpolicy.FallbackCandidates("one", 0); !slices.Equal(got, []string{"three"}) {
		t.Fatalf("fallback = %v", got)
	}
	call(t, h.PatchDisabledModels, http.MethodPatch, "", `{"models":["two","other"],"disabled":false}`)
	if len(cfg.Routing.DisabledModels) != 0 {
		t.Fatalf("disabled = %v", cfg.Routing.DisabledModels)
	}
	call(t, h.PutDisabledModels, http.MethodPut, "", `["two"]`)
	if !slices.Equal(cfg.Routing.ModelPriority, []string{"one", "two", "three"}) {
		t.Fatalf("PUT moved the model: %v", cfg.Routing.ModelPriority)
	}
	for _, body := range []string{`{"model":"two"}`, `{"disabled":true}`, `[]`} {
		if rec := call(t, h.PatchDisabledModels, http.MethodPatch, "", body); rec.Code != http.StatusBadRequest {
			t.Errorf("%s: %d, want 400", body, rec.Code)
		}
	}
}

func TestReadyAccountsLeaveOutFailedSignIns(t *testing.T) {
	manager := coreauth.NewManager(nil, nil, nil)
	for id, auth := range map[string]*coreauth.Auth{
		"ready-ok":      {ID: "ready-ok", Provider: "codex", Status: coreauth.StatusActive},
		"ready-revoked": {ID: "ready-revoked", Provider: "codex", Status: coreauth.StatusError, Unavailable: true},
	} {
		if _, err := manager.Register(context.Background(), auth); err != nil {
			t.Fatal(err)
		}
		registry.GetGlobalRegistry().RegisterClient(id, "codex", []*registry.ModelInfo{{ID: "ready-test-model"}})
		t.Cleanup(func() { registry.GetGlobalRegistry().UnregisterClient(id) })
	}
	h := &Handler{cfg: &config.Config{}, authManager: manager}
	var body struct {
		Models []registry.ModelCatalogEntry `json:"models"`
	}
	if err := json.Unmarshal(call(t, h.GetModelRouting, http.MethodGet, "", "").Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	for _, model := range body.Models {
		if model.ID == "ready-test-model" {
			if model.Available != 1 {
				t.Fatalf("accounts ready = %d, want 1", model.Available)
			}
			return
		}
	}
	t.Fatal("model is not listed")
}
