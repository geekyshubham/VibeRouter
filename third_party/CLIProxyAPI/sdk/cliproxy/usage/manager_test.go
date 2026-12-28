package usage

import (
	"context"
	"testing"
	"time"
)

type slowPlugin struct{ seen int }

func (p *slowPlugin) HandleUsage(context.Context, Record) {
	time.Sleep(time.Millisecond)
	p.seen++
}

func TestStopWaitsForTheLastRecords(t *testing.T) {
	m, plugin := NewManager(0), &slowPlugin{}
	m.Register(plugin)
	for range 50 {
		m.Publish(context.Background(), Record{})
	}
	m.Stop()
	if plugin.seen != 50 {
		t.Fatalf("%d of 50 records were delivered before Stop returned", plugin.seen)
	}
	begun := time.Now()
	NewManager(0).Stop() // never started
	if time.Since(begun) > time.Second {
		t.Fatal("Stop waited for a dispatcher that never ran")
	}
}
