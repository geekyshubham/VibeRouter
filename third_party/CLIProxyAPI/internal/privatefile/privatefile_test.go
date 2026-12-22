package privatefile

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestWriteReplacesTheFileInOneStep(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "a.json")
	if err := os.WriteFile(path, []byte("old"), 0o644); err != nil {
		t.Fatal(err)
	}
	before, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer before.Close()
	if err = Write(path, []byte("new")); err != nil {
		t.Fatal(err)
	}
	// A reader that had the old file open still sees all of it.
	old := make([]byte, 8)
	if n, _ := before.Read(old); string(old[:n]) != "old" {
		t.Errorf("open reader saw %q", old[:n])
	}
	if data, _ := os.ReadFile(path); string(data) != "new" {
		t.Errorf("content = %q", data)
	}
	if info, _ := os.Stat(path); runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Errorf("mode = %v", info.Mode())
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 1 {
		t.Errorf("left behind: %v", entries)
	}
}

func TestWriteKeepsALinkAndTheOldFileOnFailure(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("needs links and folder modes")
	}
	dir := t.TempDir()
	target, link := filepath.Join(dir, "real"), filepath.Join(t.TempDir(), "link")
	if err := os.WriteFile(target, []byte("old"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	if err := Write(link, []byte("new")); err != nil {
		t.Fatal(err)
	}
	if info, _ := os.Lstat(link); info.Mode()&os.ModeSymlink == 0 {
		t.Error("the link was replaced")
	}
	_ = os.Chmod(dir, 0o500)
	defer os.Chmod(dir, 0o700)
	if err := Write(target, []byte("lost")); err == nil {
		t.Error("writing to a read-only folder worked")
	}
	if data, _ := os.ReadFile(target); string(data) != "new" {
		t.Errorf("content = %q", data)
	}
}

func TestEnsureDirClosesAnOpenFolder(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("folder modes")
	}
	dir := filepath.Join(t.TempDir(), "open")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := EnsureDir(dir); err != nil {
		t.Fatal(err)
	}
	if info, _ := os.Stat(dir); info.Mode().Perm() != 0o700 {
		t.Errorf("mode = %v", info.Mode())
	}
}
