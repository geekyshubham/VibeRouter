package management

import (
	"testing"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/config"
	"golang.org/x/crypto/bcrypt"
)

func TestExpiringSecrets(t *testing.T) {
	var s expiringSecrets
	now := time.Now()
	ticket, _, err := s.issue("", loginTicketTTL, now)
	if err != nil {
		t.Fatal(err)
	}
	other, _, _ := s.issue("", loginTicketTTL, now)
	if ticket == other || len(ticket) < 40 {
		t.Fatal("secrets must be long and random")
	}
	if s.check(ticket+"x", true, now) {
		t.Fatal("a wrong secret was accepted")
	}
	if !s.check(ticket, true, now.Add(59*time.Second)) {
		t.Fatal("a valid secret was refused")
	}
	if s.check(ticket, true, now) {
		t.Fatal("a consumed secret was accepted again")
	}
	if s.check(other, true, now.Add(loginTicketTTL)) {
		t.Fatal("an expired secret was accepted")
	}
	if len(s.entries) != 0 {
		t.Fatal("expired secrets must be forgotten")
	}
}

func TestClientPort(t *testing.T) {
	for _, tc := range []struct {
		goos      string
		own, want int
	}{{"darwin", 8318, 8317}, {"darwin", 9000, 9000}, {"windows", 8318, 8318}, {"linux", 8318, 8318}} {
		if got := clientPort(tc.goos, tc.own); got != tc.want {
			t.Errorf("clientPort(%s, %d) = %d, want %d", tc.goos, tc.own, got, tc.want)
		}
	}
}

func TestSessionsEndWhenTheKeyChanges(t *testing.T) {
	hash := func(key string) *config.Config {
		h, err := bcrypt.GenerateFromPassword([]byte(key), bcrypt.MinCost)
		if err != nil {
			t.Fatal(err)
		}
		cfg := &config.Config{}
		cfg.RemoteManagement.SecretKey = string(h)
		return cfg
	}
	h := &Handler{failedAttempts: map[string]*attemptInfo{}, cfg: hash("first"), ticketKey: "first"}
	token, _, _ := h.consoleSessions.issue(consoleSessionPrefix, consoleSessionTTL, time.Now())

	h.SetConfig(hash("first"))
	if ok, _, _ := h.authenticateSession("127.0.0.1", true, token); !ok {
		t.Fatal("saving the same key again must not sign the console out")
	}
	h.SetConfig(hash("second"))
	if ok, _, _ := h.authenticateSession("127.0.0.1", true, token); ok {
		t.Fatal("a session outlived the key that created it")
	}
}
