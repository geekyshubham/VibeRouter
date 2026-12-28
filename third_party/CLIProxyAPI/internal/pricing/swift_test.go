package pricing

import (
	"fmt"
	"os"
	"reflect"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"
)

func swiftSource(t *testing.T, name string) string {
	t.Helper()
	data, err := os.ReadFile("../../../../src/Sources/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func between(t *testing.T, text, from, to string) string {
	t.Helper()
	_, rest, ok := strings.Cut(text, from)
	body, _, okEnd := strings.Cut(rest, to)
	if !ok || !okEnd {
		t.Fatalf("the Swift source no longer has %q ... %q", from, to)
	}
	return body
}

func num(t *testing.T, text string) float64 {
	t.Helper()
	v, err := strconv.ParseFloat(text, 64)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func quoted(text string) []string {
	var out []string
	for _, m := range regexp.MustCompile(`#?"([^"]+)"#?`).FindAllStringSubmatch(text, -1) {
		out = append(out, m[1])
	}
	return out
}

func keys(m map[string]bool) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func sorted(list []string) []string { sort.Strings(list); return list }

// The console and the Mac app must charge the same for the same request.
func TestBuiltinRatesEqualTheSwiftTable(t *testing.T) {
	source := swiftSource(t, "TokenPricingCatalog.swift")

	openAIRow := regexp.MustCompile(`"([^"]+)": openAI\(([\d.]+), ([\d.]+), cached: ([\d.]+)(, billsCacheWrites: true)?\)`)
	swift := map[string]Rate{}
	for _, m := range openAIRow.FindAllStringSubmatch(source, -1) {
		rate := openAI(num(t, m[2]), num(t, m[3]), num(t, m[4]))
		if m[5] != "" {
			rate = openAIWrites(rate.Input, rate.Output, rate.CacheRead)
		}
		swift[m[1]] = rate
	}
	compareRates(t, "OpenAI", swift, openAIRates)

	claudeRow := regexp.MustCompile(`"([^"]+)": anthropic\(([\d.]+), ([\d.]+), cacheRead: ([\d.]+)\)`)
	swift = map[string]Rate{}
	for _, m := range claudeRow.FindAllStringSubmatch(source, -1) {
		swift[m[1]] = anthropic(num(t, m[2]), num(t, m[3]), num(t, m[4]))
	}
	compareRates(t, "Claude", swift, claudeRates)

	if !strings.Contains(source, "checked "+BuiltinCheckedOn) {
		t.Errorf("BuiltinCheckedOn is %s, but the Swift table names another day", BuiltinCheckedOn)
	}
}

func compareRates(t *testing.T, vendor string, swift, table map[string]Rate) {
	t.Helper()
	if len(swift) < 20 {
		t.Fatalf("only %d %s rates were found in the Swift source", len(swift), vendor)
	}
	for id, want := range swift {
		if got, ok := table[id]; !ok || !reflect.DeepEqual(got, want) {
			t.Errorf("%s %s: Go has %+v, Swift has %+v", vendor, id, got, want)
		}
	}
	for id := range table {
		if _, ok := swift[id]; !ok {
			t.Errorf("%s %s is only in the Go table", vendor, id)
		}
	}
}

// The other vendors are priced by an ordered list of conditions. Both lists must have the same
// rates in the same order, under the same patterns.
func TestVendorRulesEqualTheSwiftRules(t *testing.T) {
	body := between(t, swiftSource(t, "TokenPricingCatalog.swift"), "private static func staticBaseRate(", "/// Legacy flat estimate.")
	row := regexp.MustCompile(`Rate\(inputPerMTok: ([\d.]+), outputPerMTok: ([\d.]+), cacheReadPerMTok: ([\d.]+)(?:, cacheWritePerMTok: ([\d.]+))?\)`)

	type goRule struct {
		when string
		rate Rate
	}
	var rules []goRule
	for _, f := range append([]family{cursorFamily}, families...) {
		unpriced := ""
		for _, r := range f.rules {
			if r.rate == nil {
				unpriced += "|" + r.when
				continue
			}
			rules = append(rules, goRule{f.when + "|" + r.when + unpriced, *r.rate})
		}
	}

	rows := row.FindAllStringSubmatchIndex(body, -1)
	if len(rows) != len(rules) {
		t.Fatalf("Swift has %d vendor rates, Go has %d", len(rows), len(rules))
	}
	last := 0
	for i, at := range rows {
		m := row.FindStringSubmatch(body[at[0]:at[1]])
		want := Rate{Input: num(t, m[1]), Output: num(t, m[2]), CacheRead: num(t, m[3])}
		if m[4] != "" {
			want.CacheWrite = price(num(t, m[4]))
		}
		condition := regexp.MustCompile(`//[^\n]*`).ReplaceAllString(body[last:at[0]], "")
		last = at[1]
		if !reflect.DeepEqual(rules[i].rate, want) {
			t.Errorf("rate %d (%s): Go has %+v, Swift has %+v", i, rules[i].when, rules[i].rate, want)
		}
		for _, pattern := range quoted(condition) {
			if !strings.Contains(rules[i].when, pattern) {
				t.Errorf("rate %d: Swift matches %q, Go matches %q", i, pattern, rules[i].when)
			}
		}
	}
}

func TestDatedPricesEqualTheSwiftOnes(t *testing.T) {
	source := swiftSource(t, "TokenPricingCatalog.swift")
	body := between(t, source, "datedPrices: [String: DatedPrice] = [", "\n    ]\n")
	step := regexp.MustCompile(`until\((\d[\d_]*), input: ([\d.]+), output: ([\d.]+), cacheRead: ([\d.]+)(, doublesAbove200k: true)?\)`)
	swift := map[string]datedPrice{}
	for _, entry := range strings.Split(body, "\n        \"")[1:] {
		id, rest, _ := strings.Cut(entry, "\"")
		dated := datedPrice{ignoresFeed: strings.Contains(rest, "ignoresFeed: true")}
		for _, m := range step.FindAllStringSubmatch(rest, -1) {
			p := until(int64(num(t, strings.ReplaceAll(m[1], "_", ""))), num(t, m[2]), num(t, m[3]), num(t, m[4]))
			if m[5] != "" {
				p = p.doublesAbove200k()
			}
			dated.earlier = append(dated.earlier, p)
		}
		swift[id] = dated
	}
	if !reflect.DeepEqual(swift, datedPrices) {
		t.Errorf("Swift has %+v\nGo has %+v", swift, datedPrices)
	}
	if want := `imageModelPattern = "` + imageModel.String() + `"`; !strings.Contains(source, want) {
		t.Errorf("the Swift source no longer has %s", want)
	}
}

func TestSurchargesAndTiersEqualTheSwiftOnes(t *testing.T) {
	source := swiftSource(t, "TokenPricingCatalog.swift")
	if got := sorted(quoted(between(t, source, "fastClaudeModels: Set<String> = [", "]"))); !reflect.DeepEqual(got, keys(fastClaudeModels)) {
		t.Errorf("fast Claude models: Swift %v, Go %v", got, keys(fastClaudeModels))
	}
	if !strings.Contains(source, fmt.Sprintf("timeIntervalSince1970: %s)", "1_803_888_000")) || ultrafastPromotionEnd.Unix() != 1_803_888_000 {
		t.Error("the end of the ultrafast promotion differs")
	}
	speeds := between(t, source, "private static func speedMultiplier(", "static func multiplier(")
	for _, part := range []string{
		"fastClaudeModels.contains(claude) ? 2 : 1", `"gpt-5-5" { return 2.5 }`, `hasPrefix("gpt-4-1") { return 1.75 }`,
		`hasPrefix("gpt-4o") { return 1.7 }`, `case "gpt-6-2-astra", "gpt-6-2-sol": return (day ?? Date()) < ultrafastPromotionEnd ? 3 : 6`,
		`case "gpt-6-astra", "gpt-6-1-sol": return 6`,
	} {
		if !strings.Contains(speeds, part) {
			t.Errorf("the Swift speed prices changed: %q is gone", part)
		}
	}
	tiers := between(t, source, "private static func staticLongContextSpec(", "private static func withStaticLongContext(")
	specs := regexp.MustCompile(`return \((\d+_\d+), ([\d.]+), ([\d.]+), ([\d.]+)\)`).FindAllStringSubmatch(tiers, -1)
	ids := []string{"claude-haiku-5-5", "gpt-6-sol", "gemini-3-1-pro", "grok-4-7"} // one for each Swift rule, in order
	if len(specs) != len(ids) {
		t.Fatalf("Swift has %d long-prompt rules, want %d", len(specs), len(ids))
	}
	for i, id := range ids {
		m := specs[i]
		want := longContext{int64(num(t, strings.ReplaceAll(m[1], "_", ""))), num(t, m[2]), num(t, m[3]), num(t, m[4])}
		if got, _ := staticLongContext(id); got != want {
			t.Errorf("long prompts of %s: Go %+v, Swift %+v", id, got, want)
		}
	}
	for i, pattern := range quoted(between(t, source, "variantSuffixPatterns = [", "\n    ]")) {
		if variantSuffixes[i].String() != pattern {
			t.Errorf("variant ending %d: Go %s, Swift %s", i, variantSuffixes[i], pattern)
		}
	}
}

func TestFeedRankingEqualsTheSwiftRanking(t *testing.T) {
	source := swiftSource(t, "RemotePricingCatalog.swift")
	for name, table := range map[string]map[string]bool{"nativeProviders": nativeProviders, "trustedProviders": trustedProviders} {
		if got := sorted(quoted(between(t, source, name+": Set<String> = [", "]"))); !reflect.DeepEqual(got, keys(table)) {
			t.Errorf("%s: Swift %v, Go %v", name, got, keys(table))
		}
	}
	var owners []string
	for _, f := range familyOwners {
		owners = append(owners, f.prefix, f.owner)
	}
	if got := quoted(between(t, source, "familyOwners: [(prefix: String, owner: String)] = [", "\n    ]")); !reflect.DeepEqual(got, owners) {
		t.Errorf("family owners: Swift %v, Go %v", got, owners)
	}
	if !strings.Contains(source, `"`+feedURL+`"`) {
		t.Errorf("the Swift app no longer reads %s", feedURL)
	}
}
