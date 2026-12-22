package claude

import (
	"os"
	"path/filepath"
	"testing"
)

func TestFileNameKeepsOrganizationsApart(t *testing.T) {
	dir := t.TempDir()
	name := func(org string) string {
		return (&ClaudeTokenStorage{Email: "ana@example.com", OrganizationUUID: org}).FileName(dir)
	}
	write := func(file, org string) {
		t.Helper()
		body := `{"type":"claude","email":"ana@example.com","organization_uuid":"` + org + `"}`
		if err := os.WriteFile(filepath.Join(dir, file), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	const usual, home, work = "claude-ana@example.com.json", "aaaaaaaa-1", "bbbbbbbb-2"
	if got := name(home); got != usual {
		t.Errorf("first login: %s", got)
	}
	write(usual, "")
	if got := name(home); got != usual {
		t.Errorf("a file without an organization is reused: %s", got)
	}
	write(usual, home)
	if got := name(home); got != usual {
		t.Errorf("same organization: %s", got)
	}
	if got := name(work); got != "claude-ana@example.com-bbbbbbbb.json" {
		t.Errorf("other organization: %s", got)
	}
	write("claude-imported.json", work)
	if got := name(work); got != "claude-imported.json" {
		t.Errorf("a login saved under another name is reused: %s", got)
	}
}
