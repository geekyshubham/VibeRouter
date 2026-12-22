//go:build unix

package privatefile

import (
	"os"
	"path/filepath"
	"syscall"
)

// accountsLockName is shared with the Mac app (AccountCredentialStore.swift).
const accountsLockName = ".viberouter-accounts.lock"

// LockAccounts waits until no other process is changing the sign-in files in dir.
func LockAccounts(dir string) (unlock func(), err error) {
	file, err := os.OpenFile(filepath.Join(dir, accountsLockName), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	for {
		err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX)
		if err != syscall.EINTR {
			break
		}
	}
	if err != nil {
		_ = file.Close()
		return nil, err
	}
	return func() { _ = file.Close() }, nil // closing releases the lock
}
