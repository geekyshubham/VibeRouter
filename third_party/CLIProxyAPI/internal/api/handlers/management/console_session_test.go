package management

import (
	"testing"
	"time"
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
