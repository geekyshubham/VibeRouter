// Package privatefile writes files that hold secrets, such as sign-ins and the config, so
// that only this user can read them and a crash never leaves half a file.
package privatefile

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

// EnsureDir creates dir for this user only, and closes it to others when it already exists.
func EnsureDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	info, err := os.Stat(dir)
	if err != nil {
		return err
	}
	if info.Mode().Perm()&0o077 != 0 {
		return os.Chmod(dir, 0o700)
	}
	return nil
}

// Write replaces the file at path in one step. Readers see the old content or the new one.
func Write(path string, data []byte) (err error) {
	// Replace the file a link points to, not the link.
	if target, errLink := filepath.EvalSymlinks(path); errLink == nil {
		path = target
	}
	// The name does not end in .json, so whatever watches the folder ignores it.
	file, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*.tmp") // mode 0600
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = file.Close()
			_ = os.Remove(file.Name())
		}
	}()
	if _, err = file.Write(data); err != nil {
		return fmt.Errorf("write %s: %w", file.Name(), err)
	}
	if err = file.Sync(); err != nil {
		return fmt.Errorf("write %s: %w", file.Name(), err)
	}
	if err = file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

// WriteJSON saves value as readable JSON in a folder only this user can open.
func WriteJSON(path string, value any) error {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	if err = EnsureDir(filepath.Dir(path)); err != nil {
		return err
	}
	return Write(path, append(data, '\n'))
}
