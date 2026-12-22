package auth

import (
	"encoding/json"
	"time"
)

// credentialFields change together when a sign-in is renewed, so they are never mixed from
// two versions of a file.
var credentialFields = []string{
	"access_token", "refresh_token", "id_token", "token", "token_type",
	"expires_in", "expires_at", "expired", "expiry", "timestamp", "last_refresh",
}

// settingFields are what the user chose for an account. Signing in again keeps them.
var settingFields = []string{
	"prefix", "proxy_url", "priority", "note", "headers", "websockets",
	"excluded_models", "excluded-models", "disable_cooling", "disable-cooling", "request_retry", "request-retry",
}

// mergeAuthFile combines two versions of a sign-in file that both started from base: mine is
// what this process wants to save, disk is what the file holds now, perhaps changed by the
// app since. Each field comes from the side that changed it.
func mergeAuthFile(base, mine, disk map[string]any) map[string]any {
	out := make(map[string]any, len(mine)+len(disk))
	pick := func(from map[string]any, field string) {
		if value, ok := from[field]; ok {
			out[field] = value
		}
	}

	credentials := make(map[string]bool, len(credentialFields))
	mineRenewed, diskRenewed := false, false
	for _, field := range credentialFields {
		credentials[field] = true
		mineRenewed = mineRenewed || !sameField(mine, base, field)
		diskRenewed = diskRenewed || !sameField(disk, base, field)
	}
	source := mine
	if diskRenewed && (!mineRenewed || renewedAfter(disk, mine)) {
		source = disk
	}
	for _, field := range credentialFields {
		pick(source, field)
	}

	for _, side := range []map[string]any{mine, disk} {
		for field := range side {
			if credentials[field] {
				continue
			}
			if sameField(mine, base, field) {
				pick(disk, field)
			} else {
				pick(mine, field)
			}
		}
	}
	return out
}

func sameField(a, b map[string]any, field string) bool {
	return fieldText(a, field) == fieldText(b, field)
}

func sameFields(a, b map[string]any) bool {
	for _, side := range []map[string]any{a, b} {
		for field := range side {
			if !sameField(a, b, field) {
				return false
			}
		}
	}
	return true
}

// fieldText writes a field as JSON, so numbers compare alike however they were decoded.
func fieldText(from map[string]any, field string) string {
	value, ok := from[field]
	if !ok && field == "disabled" {
		value, ok = false, true
	}
	if !ok {
		return ""
	}
	data, err := json.Marshal(value)
	if err != nil {
		return ""
	}
	return string(data)
}

// renewedAfter reports whether a was renewed later than b.
func renewedAfter(a, b map[string]any) bool {
	for _, field := range []string{"last_refresh", "expired", "expiry"} {
		at, okA := fieldTime(a, field)
		bt, okB := fieldTime(b, field)
		if okA && okB && !at.Equal(bt) {
			return at.After(bt)
		}
	}
	return false
}

func fieldTime(from map[string]any, field string) (time.Time, bool) {
	text, _ := from[field].(string)
	at, err := time.Parse(time.RFC3339, text)
	return at, err == nil
}
