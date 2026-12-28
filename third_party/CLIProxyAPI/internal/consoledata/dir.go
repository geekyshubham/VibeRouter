// Package consoledata is the folder the management console keeps its own data in:
// usage history, prices, limit readings and settings. It stays apart from config.yaml,
// which the Mac app rewrites, and from the accounts folder, whose files are sign-ins.
package consoledata

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/util"
)

// Dir returns the data folder for the server that uses configFilePath. It does not create it.
func Dir(configFilePath string) (string, error) {
	if base := util.WritablePath(); base != "" {
		return filepath.Join(base, "console-data"), nil
	}
	if runtime.GOOS == "darwin" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", fmt.Errorf("find the home folder: %w", err)
		}
		return filepath.Join(home, "Library", "Application Support", "VibeRouter", "console"), nil
	}
	if configFilePath == "" {
		return "", fmt.Errorf("the config file has no path")
	}
	base := configFilePath
	if info, err := os.Stat(base); err != nil || !info.IsDir() {
		base = filepath.Dir(base)
	}
	return filepath.Join(base, "console-data"), nil
}

// WriteFile replaces path in one step, readable by the owner only, and creates its folder.
func WriteFile(path string, data []byte) (err error) {
	dir := filepath.Dir(path)
	if err = os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*") // CreateTemp uses mode 0600
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = tmp.Close()
			_ = os.Remove(tmp.Name())
		}
	}()
	if _, err = tmp.Write(data); err != nil {
		return err
	}
	if err = tmp.Sync(); err != nil {
		return err
	}
	if err = tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
