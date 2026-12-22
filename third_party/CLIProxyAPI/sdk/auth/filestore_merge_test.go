package auth

import (
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/auth/claude"
	cliproxyauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
)

type fields = map[string]any

func writeAuth(t *testing.T, path string, content fields) {
	t.Helper()
	data, err := json.Marshal(content)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
}

func readAuth(t *testing.T, path string) fields {
	t.Helper()
	content, err := readJSONFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return content
}

// loadedAuth writes a sign-in and loads it the way the server does.
func loadedAuth(t *testing.T, content fields) (*FileTokenStore, *cliproxyauth.Auth, string) {
	t.Helper()
	dir := t.TempDir()
	writeAuth(t, filepath.Join(dir, "claude-a.json"), content)
	store := NewFileTokenStore()
	store.SetBaseDir(dir)
	auths, err := store.List(t.Context())
	if err != nil || len(auths) != 1 {
		t.Fatalf("list: %v %v", auths, err)
	}
	return store, auths[0], filepath.Join(dir, "claude-a.json")
}

func signIn(token, renewed string, more fields) fields {
	out := fields{"type": "claude", "access_token": "at-" + token, "refresh_token": "rt-" + token, "last_refresh": renewed}
	for key, value := range more {
		out[key] = value
	}
	return out
}

func TestSaveMergesWithTheFile(t *testing.T) {
	const early, late, latest = "2026-01-01T00:00:00Z", "2026-01-02T00:00:00Z", "2026-01-03T00:00:00Z"
	base := signIn("old", early, fields{"note": "home", "priority": 1})
	for name, test := range map[string]struct {
		mine, disk, want fields
	}{
		"nothing changed here": {
			mine: base,
			disk: signIn("app", late, fields{"note": "work", "disabled": true, "nickname": "me"}),
			want: signIn("app", late, fields{"note": "work", "disabled": true, "nickname": "me"}),
		},
		"renewed here, settings changed in the app": {
			mine: signIn("mine", late, fields{"note": "home", "priority": 1}),
			disk: signIn("old", early, fields{"note": "work", "nickname": "me"}),
			want: signIn("mine", late, fields{"note": "work", "nickname": "me"}),
		},
		"both renewed, the app later": {
			mine: signIn("mine", late, fields{"note": "home", "priority": 5}),
			disk: signIn("app", latest, fields{"note": "home", "priority": 1}),
			want: signIn("app", latest, fields{"note": "home", "priority": 5}),
		},
		"both renewed, this process later": {
			mine: signIn("mine", latest, fields{"note": "home", "priority": 1}),
			disk: signIn("app", late, fields{"note": "home", "priority": 1}),
			want: signIn("mine", latest, fields{"note": "home", "priority": 1}),
		},
		"a setting removed here": {
			mine: signIn("old", early, fields{"priority": 1}),
			disk: base,
			want: signIn("old", early, fields{"priority": 1}),
		},
		"a damaged file": {
			mine: base,
			disk: fields{},
			want: signIn("old", early, fields{"note": "home", "priority": 1, "disabled": false}),
		},
	} {
		t.Run(name, func(t *testing.T) {
			store, auth, path := loadedAuth(t, base)
			auth.Metadata = maps.Clone(test.mine) // saving adds to it
			writeAuth(t, path, test.disk)
			// The second save must not undo what the first one took from the file.
			for range 2 {
				if _, err := store.Save(t.Context(), auth); err != nil {
					t.Fatal(err)
				}
				want, _ := json.Marshal(test.want)
				got, _ := json.Marshal(readAuth(t, path))
				if string(got) != string(want) {
					t.Fatalf("file = %s\nwant   %s", got, want)
				}
			}
		})
	}
}

func TestSaveDoesNotBringBackADeletedAccount(t *testing.T) {
	store, auth, path := loadedAuth(t, signIn("old", "2026-01-01T00:00:00Z", nil))
	for name, remove := range map[string]func() error{
		"by the app":   func() error { return os.Remove(path) },
		"by the store": func() error { return store.Delete(t.Context(), path) },
	} {
		if err := remove(); err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		if _, err := store.Save(t.Context(), auth); err != nil {
			t.Fatal(err)
		}
		if readAuth(t, path) != nil {
			t.Fatalf("the account deleted %s is back", name)
		}
	}
	// Signing in to it again does create it.
	fresh := &cliproxyauth.Auth{ID: "claude-a.json", FileName: "claude-a.json", Metadata: signIn("new", "2026-01-02T00:00:00Z", nil)}
	if _, err := store.Save(t.Context(), fresh); err != nil {
		t.Fatal(err)
	}
	if got := readAuth(t, path)["access_token"]; got != "at-new" {
		t.Fatalf("access token = %v", got)
	}
}

func TestSigningInAgainKeepsOnlySettings(t *testing.T) {
	store, _, path := loadedAuth(t, signIn("old", "2026-01-01T00:00:00Z", fields{
		"note": "home", "priority": 3, "organization_uuid": "previous", "disabled": true,
	}))
	fresh := &cliproxyauth.Auth{
		ID: "claude-a.json", FileName: "claude-a.json", Provider: "claude",
		Storage: &claude.ClaudeTokenStorage{AccessToken: "at-new", RefreshToken: "rt-new", Email: "user@example.com"},
	}
	if _, err := store.Save(t.Context(), fresh); err != nil {
		t.Fatal(err)
	}
	got := readAuth(t, path)
	picked := fields{}
	for _, field := range []string{"access_token", "refresh_token", "email", "note", "priority", "organization_uuid", "disabled"} {
		if value, ok := got[field]; ok {
			picked[field] = value
		}
	}
	want := fields{"access_token": "at-new", "refresh_token": "rt-new", "email": "user@example.com", "note": "home", "priority": 3.0, "disabled": false}
	if !reflect.DeepEqual(picked, want) {
		t.Fatalf("file = %v, want %v", picked, want)
	}
}

func TestSaveReportsAFailureAndKeepsTheFile(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("needs folder modes")
	}
	store, auth, path := loadedAuth(t, signIn("old", "2026-01-01T00:00:00Z", nil))
	auth.Metadata = signIn("new", "2026-01-02T00:00:00Z", nil)
	if err := os.WriteFile(filepath.Join(filepath.Dir(path), ".viberouter-accounts.lock"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Dir(path), 0o500); err != nil {
		t.Fatal(err)
	}
	_, err := store.Save(t.Context(), auth)
	_ = os.Chmod(filepath.Dir(path), 0o700)
	if err == nil {
		t.Fatal("no error")
	}
	if got := readAuth(t, path)["access_token"]; got != "at-old" {
		t.Fatalf("access token = %v", got)
	}
	// The next save tries again.
	if _, err = store.Save(t.Context(), auth); err != nil {
		t.Fatal(err)
	}
	if got := readAuth(t, path)["access_token"]; got != "at-new" {
		t.Fatalf("access token = %v", got)
	}
}
