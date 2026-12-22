//go:build !unix

package privatefile

// LockAccounts does nothing here: only the Mac app changes sign-in files next to the server.
func LockAccounts(string) (unlock func(), err error) { return func() {}, nil }
