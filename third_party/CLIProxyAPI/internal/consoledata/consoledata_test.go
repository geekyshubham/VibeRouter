package consoledata

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func ptr[T any](v T) *T { return &v }

func TestSettingsSurviveRestartAndRefuseBadValues(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "console-data")
	store, err := OpenStore(dir)
	if err != nil || store.Get() != Defaults() {
		t.Fatalf("new store = %+v, %v", store.Get(), err)
	}
	if _, err = store.Update(Patch{UsageKeepDays: ptr(30), PricesAutoUpdate: ptr(false), AutoStartCodex: ptr(true), AutoStartWaitMinutes: ptr(0)}); err != nil {
		t.Fatal(err)
	}
	if _, err = store.Update(Patch{UsageRecording: ptr(false), LimitsRefreshMinutes: ptr(1)}); !errors.Is(err, ErrOutOfRange) {
		t.Fatalf("a 1 minute refresh was not refused: %v", err)
	}
	want := Defaults()
	want.UsageKeepDays, want.PricesAutoUpdate, want.AutoStartCodex, want.AutoStartWaitMinutes = 30, false, true, 0
	again, err := OpenStore(dir)
	if err != nil || again.Get() != want {
		t.Fatalf("after restart = %+v, %v, want %+v", again.Get(), err, want)
	}
	if on, wait := again.Get().AutoStart("codex"); !on || wait != 0 {
		t.Fatalf("Codex = %v after %v", on, wait)
	}
	if on, _ := again.Get().AutoStart("claude"); on {
		t.Fatal("only Codex can be started")
	}
	info, err := os.Stat(filepath.Join(dir, "settings.json"))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("settings file mode = %v, %v", info.Mode(), err)
	}
}

func TestDamagedSettingsFallBackToDefaults(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "settings.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := OpenStore(dir)
	if err == nil || store.Get() != Defaults() {
		t.Fatalf("damaged file = %+v, %v", store.Get(), err)
	}
}

func TestDirSitsBesideTheConfigFile(t *testing.T) {
	base := t.TempDir()
	t.Setenv("WRITABLE_PATH", base)
	if got, err := Dir("/elsewhere/config.yaml"); err != nil || got != filepath.Join(base, "console-data") {
		t.Fatalf("Dir = %q, %v", got, err)
	}
}
