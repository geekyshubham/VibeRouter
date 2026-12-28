package modelpolicy

import "testing"

func TestIsDisabled(t *testing.T) {
	Sync([]string{"gpt-5.5", "Kiro/Auto"})
	t.Cleanup(func() { Sync(nil) })

	if !IsDisabled("gpt-5.5") {
		t.Fatal("expected gpt-5.5 to be disabled")
	}
	if !IsDisabled("  GPT-5.5  ") {
		t.Fatal("expected case/whitespace-insensitive match")
	}
	if !IsDisabled("kiro/auto") {
		t.Fatal("expected kiro/auto disabled")
	}
	if IsDisabled("gpt-5.6-luna") {
		t.Fatal("did not expect unrelated model disabled")
	}
	if IsDisabled("") {
		t.Fatal("empty model id must never be reported disabled")
	}
}
