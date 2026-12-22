package cliproxy

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v7/sdk/config"
)

func TestTheAuthFolderIsPrivate(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("folder modes")
	}
	existing := filepath.Join(t.TempDir(), "existing")
	if err := os.Mkdir(existing, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{existing, filepath.Join(t.TempDir(), "new")} {
		s := &Service{cfg: &config.Config{AuthDir: dir}}
		if err := s.ensureAuthDir(); err != nil {
			t.Fatal(err)
		}
		if info, err := os.Stat(dir); err != nil || info.Mode().Perm() != 0o700 {
			t.Errorf("%s: %v %v", filepath.Base(dir), info.Mode(), err)
		}
	}
}
