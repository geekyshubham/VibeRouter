import Foundation

/// List-price catalog aligned with CodexBar `CostUsagePricing` (per-token → USD / 1M tokens).
///
/// Pipeline:
/// 1. **Detect model** from the log line (Claude `message.model`, Codex preceding `turn_context`,
///    Kiro `rts_model_state.model_id`, Grok `primaryModelId`, OpenCode session.model JSON).
/// 2. **Normalize** ID (strip provider prefixes / date suffixes).
/// 3. **Price tokens** for that model only — never blend rates across models. A model neither the
///    feed nor the table knows is unpriced ($0 and labelled), never priced as a relative.
///
/// Built-in prices checked 2026-12-28 against developers.openai.com/api/docs/pricing,
/// platform.claude.com/docs/en/about-claude/pricing, aistudio.google.com/docs/pricing,
/// docs.grok.com/developers/models and platform.kimi.ai/docs/pricing/chat. Models that have left
/// those pages keep their last known price.
enum TokenPricingCatalog {
    struct LongContextTier: Equatable {
        let thresholdTokens: Int
        let inputPerMTok: Double
        let outputPerMTok: Double
        let cacheReadPerMTok: Double
        let cacheWritePerMTok: Double?
        let cacheWrite1hPerMTok: Double?

        init(
            thresholdTokens: Int,
            inputPerMTok: Double,
            outputPerMTok: Double,
            cacheReadPerMTok: Double,
            cacheWritePerMTok: Double? = nil,
            cacheWrite1hPerMTok: Double? = nil
        ) {
            self.thresholdTokens = thresholdTokens
            self.inputPerMTok = inputPerMTok
            self.outputPerMTok = outputPerMTok
            self.cacheReadPerMTok = cacheReadPerMTok
            self.cacheWritePerMTok = cacheWritePerMTok
            self.cacheWrite1hPerMTok = cacheWrite1hPerMTok
        }
    }

    struct Rate: Equatable {
        let inputPerMTok: Double
        let outputPerMTok: Double
        let cacheReadPerMTok: Double
        let cacheWritePerMTok: Double?
        let cacheWrite1hPerMTok: Double?
        let longContextTiers: [LongContextTier]
        /// Human label for UI, e.g. "$2.50 / $15.00 per 1M"
        var listPriceLabel: String {
            String(format: "$%.2f / $%.2f per 1M tok", inputPerMTok, outputPerMTok)
        }

        var longContext: LongContextTier? { longContextTiers.first }

        init(
            inputPerMTok: Double,
            outputPerMTok: Double,
            cacheReadPerMTok: Double,
            cacheWritePerMTok: Double? = nil,
            cacheWrite1hPerMTok: Double? = nil,
            longContextTiers: [LongContextTier] = []
        ) {
            self.inputPerMTok = inputPerMTok
            self.outputPerMTok = outputPerMTok
            self.cacheReadPerMTok = cacheReadPerMTok
            self.cacheWritePerMTok = cacheWritePerMTok
            self.cacheWrite1hPerMTok = cacheWrite1hPerMTok
            self.longContextTiers = longContextTiers.sorted { $0.thresholdTokens < $1.thresholdTokens }
        }

        func scaled(by factor: Double) -> Rate {
            guard factor != 1 else { return self }
            return Rate(
                inputPerMTok: inputPerMTok * factor,
                outputPerMTok: outputPerMTok * factor,
                cacheReadPerMTok: cacheReadPerMTok * factor,
                cacheWritePerMTok: cacheWritePerMTok.map { $0 * factor },
                cacheWrite1hPerMTok: cacheWrite1hPerMTok.map { $0 * factor },
                longContextTiers: longContextTiers.map {
                    LongContextTier(
                        thresholdTokens: $0.thresholdTokens,
                        inputPerMTok: $0.inputPerMTok * factor,
                        outputPerMTok: $0.outputPerMTok * factor,
                        cacheReadPerMTok: $0.cacheReadPerMTok * factor,
                        cacheWritePerMTok: $0.cacheWritePerMTok.map { $0 * factor },
                        cacheWrite1hPerMTok: $0.cacheWrite1hPerMTok.map { $0 * factor }
                    )
                }
            )
        }

        func tier(forPromptTokens promptTokens: Int?) -> LongContextTier? {
            guard let promptTokens else { return nil }
            return longContextTiers.last { promptTokens > $0.thresholdTokens }
        }

        /// Rate for ONE request of the given full prompt size; nil never selects a tier.
        func effective(forPromptTokens promptTokens: Int?) -> Rate {
            guard let tier = tier(forPromptTokens: promptTokens) else { return self }
            let ratio = inputPerMTok > 0 ? tier.inputPerMTok / inputPerMTok : 1
            return Rate(
                inputPerMTok: tier.inputPerMTok,
                outputPerMTok: tier.outputPerMTok,
                cacheReadPerMTok: tier.cacheReadPerMTok,
                cacheWritePerMTok: tier.cacheWritePerMTok ?? cacheWritePerMTok.map { $0 * ratio },
                cacheWrite1hPerMTok: tier.cacheWrite1hPerMTok ?? cacheWrite1hPerMTok.map { $0 * ratio }
            )
        }

        /// `cacheWrite` is 5-minute writes; pass `promptTokens` only for a single request, never totals.
        func costUSD(
            input: Int,
            output: Int,
            cacheRead: Int = 0,
            cacheWrite: Int = 0,
            cacheWrite1h: Int = 0,
            promptTokens: Int? = nil
        ) -> Double {
            let r = effective(forPromptTokens: promptTokens)
            let write5m = r.cacheWritePerMTok ?? r.inputPerMTok
            let write1h = r.cacheWrite1hPerMTok ?? write5m
            return Double(input) / 1_000_000 * r.inputPerMTok
                + Double(output) / 1_000_000 * r.outputPerMTok
                + Double(cacheRead) / 1_000_000 * r.cacheReadPerMTok
                + Double(cacheWrite) / 1_000_000 * write5m
                + Double(cacheWrite1h) / 1_000_000 * write1h
        }

        func withLongContext(thresholdTokens: Int, input: Double, cache: Double, output: Double) -> Rate {
            Rate(
                inputPerMTok: inputPerMTok,
                outputPerMTok: outputPerMTok,
                cacheReadPerMTok: cacheReadPerMTok,
                cacheWritePerMTok: cacheWritePerMTok,
                cacheWrite1hPerMTok: cacheWrite1hPerMTok,
                longContextTiers: [
                    LongContextTier(
                        thresholdTokens: thresholdTokens,
                        inputPerMTok: inputPerMTok * input,
                        outputPerMTok: outputPerMTok * output,
                        cacheReadPerMTok: cacheReadPerMTok * cache,
                        cacheWritePerMTok: cacheWritePerMTok.map { $0 * cache },
                        cacheWrite1hPerMTok: cacheWrite1hPerMTok.map { $0 * cache }
                    ),
                ]
            )
        }
    }

    static let kiroUSDPerCredit: Double = 0.04

    /// How one request was billed, beyond its model and token counts.
    struct Billing: Hashable {
        enum Speed { case standard, fast, ultrafast }
        var speed = Speed.standard
        /// Batch and flex processing.
        var halfPrice = false
        /// US-only inference (Claude `inference_geo`).
        var usOnly = false

        static let standard = Billing()

        init(speed: Speed = .standard, halfPrice: Bool = false, usOnly: Bool = false) {
            self.speed = speed
            self.halfPrice = halfPrice
            self.usOnly = usOnly
        }

        /// From the tier Codex records; OpenAI renamed "priority" to "fast".
        init(openAITier tier: String?) {
            switch tier?.lowercased() {
            case "fast", "priority": self.init(speed: .fast)
            case "ultrafast": self.init(speed: .ultrafast)
            case "flex", "batch": self.init(halfPrice: true)
            default: self.init()
            }
        }

        /// From a Claude `usage` object. Its "priority" tier is a prepaid commitment, not a surcharge.
        init(claudeSpeed speed: String?, tier: String?, geo: String?) {
            self.init(
                speed: speed?.lowercased() == "fast" ? .fast : .standard,
                halfPrice: tier?.lowercased() == "batch",
                usOnly: geo?.lowercased() == "us"
            )
        }

        /// One byte for the scan cache.
        var code: UInt8 {
            let speedCode: UInt8 = speed == .fast ? 1 : speed == .ultrafast ? 2 : 0
            return speedCode | (halfPrice ? 4 : 0) | (usOnly ? 8 : 0)
        }

        init(code: UInt8) {
            self.init(
                speed: code & 3 == 1 ? .fast : code & 3 == 2 ? .ultrafast : .standard,
                halfPrice: code & 4 != 0,
                usOnly: code & 8 != 0
            )
        }
    }

    /// Anthropic bills server-side web searches per use.
    static let webSearchUSD = 0.01

    // MARK: - Normalize (CodexBar-compatible)

    /// Canonical model id for pricing lookup + analytics grouping.
    static func normalizeModelID(_ raw: String?) -> String? {
        guard var name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        // Strip "[Codex] gpt-5" style labels
        if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
            name = String(name[name.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        // provider/model or anthropic.claude-…
        if name.hasPrefix("openai/") { name = String(name.dropFirst("openai/".count)) }
        if name.hasPrefix("anthropic.") { name = String(name.dropFirst("anthropic.".count)) }
        if name.hasPrefix("xai/") { name = String(name.dropFirst("xai/".count)) }
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...])
        }
        // Bedrock-style …claude-xxx tail after last dot when tail starts with claude-
        if let lastDot = name.lastIndex(of: "."), name.contains("claude-") {
            let tail = String(name[name.index(after: lastDot)...])
            if tail.hasPrefix("claude-") { name = tail }
        }
        // Strip :0 / -v1:0 suffixes
        if let r = name.range(of: #"-v\d+:\d+$"#, options: .regularExpression) {
            name.removeSubrange(r)
        }
        // Strip dated suffix -20251001 if base is known later via contains matching
        if let r = name.range(of: #"-\d{8}$"#, options: .regularExpression) {
            let base = String(name[..<r.lowerBound])
            if !base.isEmpty { name = base }
        }
        // Kiro uses dots in versions (claude-opus-4.8) — normalize to dashes for matching
        // but keep a form that still contains family tokens.
        return name.isEmpty ? nil : name
    }

    /// Canonical lower-cased, dash-versioned key for pricing lookup and remote-feed matching
    /// (e.g. "GPT-5.4", "openai/gpt-5.4" → "gpt-5-4"). Mirrors the key `rate()` matches on so the
    /// remote catalog and the static rules key models identically.
    static func dashedKey(_ raw: String?) -> String? {
        // Labels this app adds, such as " (estimated)", are not part of the id.
        let bare = raw?.replacingOccurrences(of: #" \([^)]*\)$"#, with: "", options: .regularExpression)
        guard let normalized = normalizeModelID(bare) else { return nil }
        return normalized.lowercased()
            .replacingOccurrences(of: #"\[[^\]]*\]$"#, with: "", options: .regularExpression) // context size: "[1m]"
            .replacingOccurrences(of: ".", with: "-")
    }

    /// Zero for a model nobody has a price for; ask `isUnpriced` before showing it as a price.
    static func rate(forModel rawModel: String?, at date: Date = Date()) -> Rate {
        knownRate(forModel: rawModel, at: date) ?? free
    }

    /// The model's list price at that time, or nil when neither the feed nor the built-in table knows it.
    static func knownRate(forModel rawModel: String?, at date: Date = Date()) -> Rate? {
        priceList(forModel: rawModel).rate(at: date)
    }

    /// A model's list price over time.
    struct PriceList {
        struct Period {
            let until: Date
            let rate: Rate
        }

        /// Prices that have ended or will end, the oldest first.
        var earlier: [Period] = []
        /// The price after the last of them; nil when nobody knows it.
        var current: Rate?

        /// Position of the price in force: an index into `earlier`, or its count for `current`.
        func period(at date: Date) -> Int {
            earlier.isEmpty ? 0 : earlier.firstIndex { date < $0.until } ?? earlier.count
        }

        func rate(inPeriod index: Int) -> Rate? { index < earlier.count ? earlier[index].rate : current }
        func rate(at date: Date) -> Rate? { rate(inPeriod: period(at: date)) }
    }

    static func priceList(forModel rawModel: String?) -> PriceList {
        guard let rawModel, !unpricedModelIDs.contains(rawModel), !rawModel.hasSuffix(unpricedSuffix) else { return PriceList() }
        // When auto-update is off, ignore any in-memory/disk feed so estimates match the
        // built-in table only (as the Settings copy promises).
        let usesFeed = AppSettings.shared.autoUpdatePricing
        let version = usesFeed ? RemotePricingCatalog.generation : -1
        memoLock.lock()
        if memoVersion != version {
            memoVersion = version
            memo = [:]
        }
        let known = memo[rawModel]
        memoLock.unlock()
        if let known { return known }

        let prices = dashedKey(rawModel).map { lookUp(dashedKey: $0, usesFeed: usesFeed) } ?? PriceList()
        memoLock.lock()
        if memoVersion == version { memo[rawModel] = prices }
        memoLock.unlock()
        return prices
    }

    private static let memoLock = NSLock()
    private static var memoVersion = 0
    private static var memo: [String: PriceList] = [:]

    private static func lookUp(dashedKey dashed: String, usesFeed: Bool) -> PriceList {
        if isFreeKey(dashed) { return PriceList(current: free) }
        // Images cost many times more than text, and no log here says which tokens were an image.
        if matches(dashed, imageModelPattern) { return PriceList() }
        for key in remoteLookupKeys(forDashedKey: dashed) + [claudeKey(dashed)].compactMap({ $0 }) {
            let dated = datedPrices[key]
            let fed = usesFeed && dated?.ignoresFeed != true ? RemotePricingCatalog.rate(forDashedID: key) : nil
            guard dated != nil || fed != nil else { continue }
            let current = fed.map { rate in
                let tiered = rate.longContextTiers.isEmpty ? withStaticLongContext(rate, dashedKey: dashed) : rate
                return key.contains("fast") ? tiered : surcharged(tiered, forSpeedNamedIn: dashed)
            }
            return PriceList(earlier: dated?.earlier ?? [], current: current ?? staticRate(dashedKey: dashed))
        }
        return PriceList(current: staticRate(dashedKey: dashed))
    }

    /// Built-in table only (no feed), including static long-context tiers. Zero when unknown.
    static func staticRate(forModel rawModel: String?, at date: Date = Date()) -> Rate {
        guard let dashed = dashedKey(rawModel) else { return free }
        let dated = remoteLookupKeys(forDashedKey: dashed).lazy.compactMap { datedPrices[$0] }.first
        return PriceList(earlier: dated?.earlier ?? [], current: staticRate(dashedKey: dashed)).rate(at: date) ?? free
    }

    // MARK: - Prices that change on a day

    private struct DatedPrice {
        var earlier: [PriceList.Period]
        /// The feed only has old or wrong resellers' prices for this id.
        var ignoresFeed = false
    }

    private static func until(
        _ end: TimeInterval, input: Double, output: Double, cacheRead: Double, doublesAbove200k: Bool = false
    ) -> PriceList.Period {
        let rate = Rate(inputPerMTok: input, outputPerMTok: output, cacheReadPerMTok: cacheRead)
        return PriceList.Period(
            until: Date(timeIntervalSince1970: end),
            rate: doublesAbove200k ? rate.withLongContext(thresholdTokens: 200_000, input: 2, cache: 2, output: 1.5) : rate
        )
    }

    /// What the vendor charged before the built-in price below, which the feed cannot tell: it holds one
    /// price per model. Exact ids and their variants.
    ///
    /// - aistudio.google.com/docs/pricing: Gemini 3.8 Flash and 3.6 Flash cost half "through December 31,
    ///   2026"; 3.7 Flash is served by 3.8 Flash. The page names no time zone, so midnight is Pacific time,
    ///   as for Google's daily limits.
    /// - aistudio.google.com/docs/deprecations: since December 1, 2026, gemini-2.5-pro is answered by
    ///   Gemini 3.8 Flash "at Gemini 3.8 Flash rates".
    /// - docs.grok.com/developers/migration/may-15-retirement: since noon Pacific time that day, these ids
    ///   are billed "at grok-4.3 pricing".
    private static let datedPrices: [String: DatedPrice] = [
        "gemini-3-8-flash": DatedPrice(earlier: [until(1_798_790_400, input: 0.75, output: 3.75, cacheRead: 0.075)]),
        "gemini-3-7-flash": DatedPrice(earlier: [until(1_798_790_400, input: 0.75, output: 3.75, cacheRead: 0.075)]),
        "gemini-3-6-flash": DatedPrice(earlier: [until(1_798_790_400, input: 0.75, output: 3.75, cacheRead: 0.075)]),
        "gemini-2-5-pro": DatedPrice(earlier: [
            until(1_796_112_000, input: 1.25, output: 10, cacheRead: 0.125, doublesAbove200k: true),
            until(1_798_790_400, input: 0.75, output: 3.75, cacheRead: 0.075),
        ]),
        "grok-4-1-fast": DatedPrice(earlier: [until(1_778_871_600, input: 0.2, output: 0.5, cacheRead: 0.05)], ignoresFeed: true),
        "grok-4-1-fast-reasoning": DatedPrice(earlier: [until(1_778_871_600, input: 0.2, output: 0.5, cacheRead: 0.05)], ignoresFeed: true),
        "grok-4-1-fast-non-reasoning": DatedPrice(earlier: [until(1_778_871_600, input: 0.2, output: 0.5, cacheRead: 0.05)], ignoresFeed: true),
        "grok-4-fast": DatedPrice(earlier: [until(1_778_871_600, input: 0.2, output: 0.5, cacheRead: 0.05)], ignoresFeed: true),
        "grok-4-fast-reasoning": DatedPrice(earlier: [until(1_778_871_600, input: 0.2, output: 0.5, cacheRead: 0.05)], ignoresFeed: true),
        "grok-4-fast-non-reasoning": DatedPrice(earlier: [until(1_778_871_600, input: 0.2, output: 0.5, cacheRead: 0.05)], ignoresFeed: true),
        "gpt-image-2": DatedPrice(earlier: [], ignoresFeed: true),
    ]

    private static let imageModelPattern = "gemini.*-(image|nano-banana)(-|$)"

    /// Exact key first, then variant suffixes peeled off ("gpt-5-6-luna-max" → "gpt-5-6-luna").
    static func remoteLookupKeys(forDashedKey dashed: String) -> [String] {
        var keys = [dashed]
        var current = dashed
        while let next = strippingVariantSuffix(current), next != current, next.contains("-") {
            keys.append(next)
            current = next
        }
        return keys
    }

    /// Long-context threshold the built-in rules assume for a model family (nil = no tier).
    static func staticLongContextThreshold(forDashedKey dashed: String) -> Int? {
        staticLongContextSpec(dashed)?.threshold
    }

    private static let free = Rate(
        inputPerMTok: 0, outputPerMTok: 0, cacheReadPerMTok: 0, cacheWritePerMTok: 0, cacheWrite1hPerMTok: 0
    )

    // Free-tier ids ("…-free") are $0 by definition (e.g. x-preview-f-free).
    private static func isFreeKey(_ dashed: String) -> Bool {
        dashed.split(separator: "-").contains("free")
    }

    private static let variantSuffixPatterns = [
        #"-exp(-[a-z0-9]+)*$"#,
        #"-preview(-[a-z0-9]+)*$"#,
        #"-thinking$"#,
        #"-fast$"#,
        #"-(high|low|medium|xhigh|minimal)$"#,
        #"-max$"#,
    ]

    private static func strippingVariantSuffix(_ key: String) -> String? {
        for pattern in variantSuffixPatterns {
            if let r = key.range(of: pattern, options: .regularExpression), r.lowerBound > key.startIndex {
                return String(key[..<r.lowerBound])
            }
        }
        return nil
    }

    private static func matches(_ key: String, _ pattern: String) -> Bool {
        key.range(of: pattern, options: .regularExpression) != nil
    }

    private static func staticLongContextSpec(_ d: String) -> (threshold: Int, input: Double, cache: Double, output: Double)? {
        if claudeKey(d) == "claude-haiku-5-5" { return (100_000, 5, 5, 5) }
        let openAI = matches(d, #"gpt-(5-[456]|6)(-|$)"#)
            && !matches(d, #"gpt-5-4-(mini|nano)"#)
            && !matches(d, #"gpt-5-[56]-cyber"#)
        if openAI || d.contains("codex-auto-review") { return (272_000, 2, 2, 1.5) }
        if matches(d, #"gemini-3(-\d+)?-pro"#), !matches(d, imageModelPattern) { return (200_000, 2, 2, 1.5) }
        if d.contains("grok"), !d.contains("composer"), !d.contains("mini"),
           d.contains("grok-4") || d.contains("grok-code") || d.split(separator: "-").contains("build")
        {
            return (200_000, 2, 2, 2)
        }
        return nil
    }

    private static func withStaticLongContext(_ rate: Rate, dashedKey d: String) -> Rate {
        guard let spec = staticLongContextSpec(d) else { return rate }
        return rate.withLongContext(thresholdTokens: spec.threshold, input: spec.input, cache: spec.cache, output: spec.output)
    }

    private static func staticRate(dashedKey d: String) -> Rate? {
        if isFreeKey(d) { return free }
        return staticBaseRate(d).map { surcharged(withStaticLongContext($0, dashedKey: d), forSpeedNamedIn: d) }
    }

    /// Cursor names the fast mode of a model in its id ("gpt-6-sol-fast").
    private static func surcharged(_ rate: Rate, forSpeedNamedIn d: String) -> Rate {
        guard d.split(separator: "-").contains("fast") else { return rate }
        return rate.scaled(by: speedMultiplier(.fast, dashedKey: d, on: nil))
    }

    // MARK: - Fast mode and service tiers

    private static let fastClaudeModels: Set<String> = [
        "claude-fable-5-2", "claude-mythos-5-2", "claude-opus-5-6", "claude-opus-5-5", "claude-opus-5",
    ]
    /// Ultrafast on GPT-6.2 costs 3x until this day (Pacific time) and 6x from it on.
    private static let ultrafastPromotionEnd = Date(timeIntervalSince1970: 1_803_888_000)

    /// 1 for a model the vendor does not sell at that speed.
    private static func speedMultiplier(_ speed: Billing.Speed, dashedKey d: String, on day: Date?) -> Double {
        switch speed {
        case .standard:
            return 1
        case .fast:
            if let claude = claudeKey(d) { return fastClaudeModels.contains(claude) ? 2 : 1 }
            guard let model = openAIKey(d), !matches(model, "-(pro|nano|cyber)(-|$)") else { return 1 }
            if model == "gpt-5-5" { return 2.5 }
            if model.hasPrefix("gpt-4-1") { return 1.75 }
            if model.hasPrefix("gpt-4o") { return 1.7 }
            return 2
        case .ultrafast:
            switch openAIKey(d) {
            case "gpt-6-2-astra", "gpt-6-2-sol": return (day ?? Date()) < ultrafastPromotionEnd ? 3 : 6
            case "gpt-6-astra", "gpt-6-1-sol": return 6
            default: return 1
            }
        }
    }

    static func multiplier(for billing: Billing, model: String?, on day: Date? = nil) -> Double {
        guard billing != .standard, let d = dashedKey(model) else { return 1 }
        // A name that already says "fast" carries the surcharge in its rate.
        let named = d.split(separator: "-").contains("fast")
        return (named ? 1 : speedMultiplier(billing.speed, dashedKey: d, on: day))
            * (billing.halfPrice ? 0.5 : 1)
            * (billing.usOnly && claudeKey(d) != nil ? 1.1 : 1)
    }

    // MARK: - Built-in table

    private static func anthropic(_ input: Double, _ output: Double, cacheRead: Double) -> Rate {
        Rate(
            inputPerMTok: input,
            outputPerMTok: output,
            cacheReadPerMTok: cacheRead,
            cacheWritePerMTok: input * 1.25,
            cacheWrite1hPerMTok: input * 2
        )
    }

    private static func openAI(_ input: Double, _ output: Double, cached: Double, billsCacheWrites: Bool = false) -> Rate {
        Rate(
            inputPerMTok: input,
            outputPerMTok: output,
            cacheReadPerMTok: cached,
            cacheWritePerMTok: billsCacheWrites ? input * 1.25 : nil
        )
    }

    /// Exact ids: a model that is not listed is unpriced, whatever its name resembles.
    private static let openAIRates: [String: Rate] = [
        "gpt-6-3-astra": openAI(8, 40, cached: 0.4, billsCacheWrites: true),
        "gpt-6-2-astra": openAI(8, 40, cached: 0.4, billsCacheWrites: true),
        "gpt-6-2-sol": openAI(2, 10, cached: 0.1, billsCacheWrites: true),
        "gpt-6-2-cyber": openAI(40, 200, cached: 2, billsCacheWrites: true),
        "gpt-6-1-sol": openAI(2, 10, cached: 0.1, billsCacheWrites: true),
        "gpt-6-1-terra": openAI(1, 5, cached: 0.05, billsCacheWrites: true),
        "gpt-6-astra": openAI(10, 50, cached: 1, billsCacheWrites: true),
        "gpt-6-sol": openAI(2, 10, cached: 0.2, billsCacheWrites: true),
        "gpt-6-luna": openAI(0.1, 0.5, cached: 0.01, billsCacheWrites: true),
        "gpt-6-cyber": openAI(20, 100, cached: 2, billsCacheWrites: true),
        "gpt-5-6-sol": openAI(5, 30, cached: 0.5, billsCacheWrites: true),
        "gpt-5-6": openAI(5, 30, cached: 0.5, billsCacheWrites: true), // the bare id is Sol
        "gpt-5-6-terra": openAI(2, 12, cached: 0.2, billsCacheWrites: true),
        "gpt-5-6-luna": openAI(0.2, 1.2, cached: 0.02, billsCacheWrites: true),
        "gpt-5-6-cyber": openAI(12.5, 75, cached: 1.25, billsCacheWrites: true),
        "gpt-5-5": openAI(5, 30, cached: 0.5),
        "gpt-5-5-pro": openAI(30, 180, cached: 0),
        "gpt-5-5-cyber": openAI(12.5, 75, cached: 1.25),
        "chat-latest": openAI(5, 30, cached: 0.5),
        "codex-auto-review": openAI(5, 30, cached: 0.5),
        "gpt-5-4": openAI(2.5, 15, cached: 0.25),
        "gpt-5-4-pro": openAI(30, 180, cached: 0),
        "gpt-5-4-mini": openAI(0.75, 4.5, cached: 0.075),
        "gpt-5-4-nano": openAI(0.2, 1.25, cached: 0.02),
        "gpt-5-3-codex": openAI(1.75, 14, cached: 0.175),
        "gpt-5-3-codex-spark": openAI(0, 0, cached: 0),
        "gpt-5-2": openAI(1.75, 14, cached: 0.175),
        "gpt-5-2-codex": openAI(1.75, 14, cached: 0.175),
        "gpt-5-2-pro": openAI(21, 168, cached: 0),
        "gpt-5-1": openAI(1.25, 10, cached: 0.125),
        "gpt-5-1-codex": openAI(1.25, 10, cached: 0.125),
        "gpt-5-1-codex-mini": openAI(0.25, 2, cached: 0.025),
        "gpt-5": openAI(1.25, 10, cached: 0.125),
        "gpt-5-codex": openAI(1.25, 10, cached: 0.125),
        "gpt-5-codex-mini": openAI(0.25, 2, cached: 0.025),
        "gpt-5-search-api": openAI(1.25, 10, cached: 0.125),
        "gpt-5-pro": openAI(15, 120, cached: 0),
        "gpt-5-mini": openAI(0.25, 2, cached: 0.025),
        "gpt-5-nano": openAI(0.05, 0.4, cached: 0.005),
        "gpt-4-1": openAI(2, 8, cached: 0.5),
        "gpt-4-1-mini": openAI(0.4, 1.6, cached: 0.1),
        "gpt-4o": openAI(2.5, 10, cached: 1.25),
        "gpt-4o-mini": openAI(0.15, 0.6, cached: 0.075),
        "o3": openAI(2, 8, cached: 0.5),
        "gpt-image-2": openAI(5, 30, cached: 1.25), // text prompt, image answer; pictures in the prompt cost 8
        "o1": openAI(15, 60, cached: 7.5),
    ]

    private static let claudeRates: [String: Rate] = [
        "claude-fable-5-2": anthropic(8, 40, cacheRead: 0.2),
        "claude-mythos-5-2": anthropic(8, 40, cacheRead: 0.2),
        "claude-fable-5-1": anthropic(10, 50, cacheRead: 0.25),
        "claude-mythos-5-1": anthropic(10, 50, cacheRead: 0.25),
        "claude-fable-5": anthropic(10, 50, cacheRead: 1),
        "claude-mythos-5": anthropic(10, 50, cacheRead: 1),
        "claude-mythos-preview": anthropic(10, 50, cacheRead: 1),
        "claude-opus-5-6": anthropic(4, 20, cacheRead: 0.2),
        "claude-opus-5-5": anthropic(4, 20, cacheRead: 0.2),
        "claude-opus-5": anthropic(5, 25, cacheRead: 0.5),
        "claude-opus-4-8": anthropic(5, 25, cacheRead: 0.5),
        "claude-opus-4-7": anthropic(5, 25, cacheRead: 0.5),
        "claude-opus-4-6": anthropic(5, 25, cacheRead: 0.5),
        "claude-opus-4-5": anthropic(5, 25, cacheRead: 0.5),
        "claude-opus-4-1": anthropic(15, 75, cacheRead: 1.5),
        "claude-opus-4": anthropic(15, 75, cacheRead: 1.5),
        "claude-opus-3": anthropic(15, 75, cacheRead: 1.5),
        "claude-sonnet-5-6": anthropic(2, 10, cacheRead: 0.1),
        "claude-sonnet-5-5": anthropic(2, 10, cacheRead: 0.1),
        "claude-sonnet-5": anthropic(2, 10, cacheRead: 0.2),
        "claude-sonnet-4-6": anthropic(3, 15, cacheRead: 0.3),
        "claude-sonnet-4-5": anthropic(3, 15, cacheRead: 0.3),
        "claude-sonnet-4": anthropic(3, 15, cacheRead: 0.3),
        "claude-sonnet-3-7": anthropic(3, 15, cacheRead: 0.3),
        "claude-sonnet-3-5": anthropic(3, 15, cacheRead: 0.3),
        "claude-haiku-5-5": anthropic(0.1, 0.5, cacheRead: 0.01), // prompts over 100k: see staticLongContextSpec
        "claude-haiku-4-5": anthropic(1, 5, cacheRead: 0.1),
        "claude-haiku-3-5": anthropic(0.8, 4, cacheRead: 0.08),
    ]

    /// OpenAI's own id behind a variant name ("gpt-5-6-luna-max-fast" → "gpt-5-6-luna"), or nil for other vendors.
    private static func openAIKey(_ d: String) -> String? {
        guard matches(d, #"^(cursor-)?(gpt-|codex|chatgpt-|chat-latest|o\d)"#) else { return nil }
        let id = d.hasPrefix("cursor-") ? String(d.dropFirst("cursor-".count)) : d
        // Snapshots are dated with dashes ("gpt-5-4-2026-03-05").
        let undated = id.replacingOccurrences(of: #"-20\d\d-\d\d-\d\d$"#, with: "", options: .regularExpression)
        let keys = remoteLookupKeys(forDashedKey: undated)
        return keys.first { openAIRates[$0] != nil } ?? undated
    }

    /// Anthropic's id behind any order or variant the tools use ("claude-4-6-opus-high-thinking" →
    /// "claude-opus-4-6"). Nil for other vendors, and a word nobody recognises stays in the key so
    /// a new model never passes for an old one.
    private static func claudeKey(_ d: String) -> String? {
        let families: Set<String> = ["opus", "sonnet", "haiku", "fable", "mythos"]
        var words = d.split(separator: "-").map(String.init)
        if words.first == "cursor" || words.first == "gemini" { words.removeFirst() } // reseller prefixes
        guard words.first == "claude" || words.first.map(families.contains) == true,
              let family = words.first(where: families.contains)
        else { return nil }
        let variants: Set<String> = [
            "claude", "thinking", "fast", "high", "low", "medium", "xhigh", "minimal", "max", "latest", "v1", "1m",
        ]
        let rest = words.filter { $0 != family && !variants.contains($0) }
        return (["claude", family] + rest).joined(separator: "-")
    }

    private static func staticBaseRate(_ d: String) -> Rate? {
        // --- Cursor (checked first so "cursor-auto" never reaches a generic rule) ---
        if d.hasPrefix("cursor-auto") {
            return Rate(inputPerMTok: 1.25, outputPerMTok: 6.0, cacheReadPerMTok: 0.25, cacheWritePerMTok: 1.25)
        }
        if d.hasPrefix("composer") || d.contains("-composer") {
            return Rate(inputPerMTok: 0.5, outputPerMTok: 2.5, cacheReadPerMTok: 0.05)
        }

        if let model = openAIKey(d) { return openAIRates[model] }
        if let model = claudeKey(d) { return claudeRates[model] }

        // --- Google (most-specific first) ---
        if d.contains("gemini") {
            if d.contains("3-8-flash-cyber") {
                return Rate(inputPerMTok: 1.5, outputPerMTok: 7.5, cacheReadPerMTok: 0.15)
            }
            if d.contains("3-5-flash-lite") {
                return Rate(inputPerMTok: 0.3, outputPerMTok: 2.5, cacheReadPerMTok: 0.03)
            }
            if d.contains("3-5-flash") {
                return Rate(inputPerMTok: 1.5, outputPerMTok: 9.0, cacheReadPerMTok: 0.15)
            }
            if matches(d, #"gemini-3-[678]-flash"#) { // half until 2027: see datedPrices
                return Rate(inputPerMTok: 1.5, outputPerMTok: 7.5, cacheReadPerMTok: 0.15)
            }
            if d.contains("3-1-flash-lite") {
                return Rate(inputPerMTok: 0.25, outputPerMTok: 1.5, cacheReadPerMTok: 0.025)
            }
            if d.contains("3-1-flash") || d.contains("gemini-3-flash") {
                return Rate(inputPerMTok: 0.5, outputPerMTok: 3.0, cacheReadPerMTok: 0.05)
            }
            if d.contains("2-5-flash-lite") {
                return Rate(inputPerMTok: 0.1, outputPerMTok: 0.4, cacheReadPerMTok: 0.01)
            }
            if d.contains("2-5-flash") {
                return Rate(inputPerMTok: 0.3, outputPerMTok: 2.5, cacheReadPerMTok: 0.03)
            }
            if d.contains("2-0-flash") {
                return Rate(inputPerMTok: 0.1, outputPerMTok: 0.4, cacheReadPerMTok: 0.025)
            }
            if matches(d, #"gemini-3(-1)?-pro"#) {
                return Rate(inputPerMTok: 2.0, outputPerMTok: 12.0, cacheReadPerMTok: 0.2)
            }
            if d.contains("2-5-pro") { // now Gemini 3.8 Flash: see datedPrices
                return Rate(inputPerMTok: 1.5, outputPerMTok: 7.5, cacheReadPerMTok: 0.15)
            }
            return nil
        }

        // --- xAI ---
        if d.contains("grok") {
            // grok-build, grok-build-0-1, grok-4-6-build.
            if d.contains("grok-build") || matches(d, "grok-4-[67]-build") || d.contains("grok-code") {
                return Rate(inputPerMTok: 1.0, outputPerMTok: 2.0, cacheReadPerMTok: 0.2)
            }
            if matches(d, #"grok-4(-1)?-fast"#) { // now Grok 4.3: see datedPrices
                return Rate(inputPerMTok: 1.25, outputPerMTok: 2.5, cacheReadPerMTok: 0.2)
            }
            if d.contains("grok-4-20") || d.contains("grok-4-3") {
                return Rate(inputPerMTok: 1.25, outputPerMTok: 2.5, cacheReadPerMTok: 0.2)
            }
            if d.contains("grok-4-5") {
                return Rate(inputPerMTok: 2.0, outputPerMTok: 6.0, cacheReadPerMTok: 0.3)
            }
            guard matches(d, "grok-4-[67](-|$)") else { return nil }
            return Rate(inputPerMTok: 2.0, outputPerMTok: 6.0, cacheReadPerMTok: 0.5)
        }

        // --- Open-weight / China ---
        if d.contains("deepseek-v4") {
            if d.contains("flash") {
                return Rate(inputPerMTok: 0.15, outputPerMTok: 0.6, cacheReadPerMTok: 0.003)
            }
            guard d.contains("deepseek-v4-pro") else { return nil }
            return Rate(inputPerMTok: 0.435, outputPerMTok: 0.87, cacheReadPerMTok: 0.003625)
        }
        if d.contains("qwen3-8-max") {
            return Rate(inputPerMTok: 2.0, outputPerMTok: 6.0, cacheReadPerMTok: 0.25, cacheWritePerMTok: 2.5)
        }
        if d.contains("muse-spark") {
            if d.hasSuffix("-contributor") {
                return Rate(inputPerMTok: 0.1, outputPerMTok: 0.2, cacheReadPerMTok: 0.002)
            }
            return Rate(inputPerMTok: 1.25, outputPerMTok: 4.25, cacheReadPerMTok: 0.15)
        }
        if d.contains("kimi") || d.contains("moonshot") {
            if d.contains("kimi-k3-1-pro-highspeed") {
                return Rate(inputPerMTok: 4.0, outputPerMTok: 20.0, cacheReadPerMTok: 0.2)
            }
            if d.contains("kimi-k3-1-pro") {
                return Rate(inputPerMTok: 2.0, outputPerMTok: 10.0, cacheReadPerMTok: 0.2)
            }
            if d.contains("kimi-k3-2-flash") {
                return Rate(inputPerMTok: 0.3, outputPerMTok: 1.2, cacheReadPerMTok: 0.006)
            }
            if d.contains("kimi-k3") {
                return Rate(inputPerMTok: 3.0, outputPerMTok: 15.0, cacheReadPerMTok: 0.3)
            }
            if d.contains("kimi-k2-7-code-highspeed") {
                return Rate(inputPerMTok: 1.9, outputPerMTok: 8.0, cacheReadPerMTok: 0.38)
            }
            if d.contains("kimi-k2-7") {
                return Rate(inputPerMTok: 0.95, outputPerMTok: 4.0, cacheReadPerMTok: 0.19)
            }
            if d.contains("kimi-k2-5") {
                return Rate(inputPerMTok: 0.6, outputPerMTok: 3.0, cacheReadPerMTok: 0.1)
            }
            guard d.contains("kimi-k2-6") else { return nil }
            return Rate(inputPerMTok: 0.95, outputPerMTok: 4.0, cacheReadPerMTok: 0.16)
        }
        if d.contains("glm-5") {
            if d.contains("flashx") {
                return Rate(inputPerMTok: 0.37, outputPerMTok: 1.25, cacheReadPerMTok: 0.075)
            }
            if d.contains("flash") {
                return Rate(inputPerMTok: 0.15, outputPerMTok: 0.5, cacheReadPerMTok: 0.03)
            }
            if matches(d, "glm-5-[123]") {
                return Rate(inputPerMTok: 1.4, outputPerMTok: 4.4, cacheReadPerMTok: 0.26)
            }
            guard !matches(d, #"glm-5-\d"#) else { return nil }
            return Rate(inputPerMTok: 1.0, outputPerMTok: 3.2, cacheReadPerMTok: 0.2)
        }

        return nil
    }

    /// Legacy flat estimate. Pass `promptTokens` only when the counts describe ONE request.
    static func estimateUSD(
        model: String?,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        cacheWrite1hTokens: Int = 0,
        promptTokens: Int? = nil,
        day: Date? = nil
    ) -> Double {
        rate(forModel: model, at: day ?? Date()).costUSD(
            input: inputTokens,
            output: outputTokens,
            cacheRead: cacheReadTokens,
            cacheWrite: cacheWriteTokens,
            cacheWrite1h: cacheWrite1hTokens,
            promptTokens: promptTokens
        )
    }

    static let unpricedSuffix = " (unpriced)"
    /// Sentinels for usage whose model is unknown, so no family rate is invented for them.
    static let unpricedModelIDs: Set<String> = ["gemini-unknown", "antigravity-unknown"]

    static func isUnpriced(_ model: String?) -> Bool {
        guard let model else { return false }
        return knownRate(forModel: model) == nil
    }

    /// Per-request cost with long-context tiers; prompt defaults to the sum of the input parts.
    static func requestCostUSD(
        model: String?,
        uncachedInput: Int,
        cacheRead: Int = 0,
        cacheWrite5m: Int = 0,
        cacheWrite1h: Int = 0,
        output: Int,
        promptTokens: Int? = nil,
        billing: Billing = .standard,
        day: Date? = nil
    ) -> Double {
        guard let rate = knownRate(forModel: model, at: day ?? Date()) else { return 0 }
        let prompt = promptTokens ?? (uncachedInput + cacheRead + cacheWrite5m + cacheWrite1h)
        return rate.costUSD(
            input: uncachedInput,
            output: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite5m,
            cacheWrite1h: cacheWrite1h,
            promptTokens: prompt
        ) * multiplier(for: billing, model: model, on: day)
    }

    /// Kiro analytics $ is credits × overage rate ($0.04, est.), not an API-equivalent or the invoice.
    /// Do **not** substitute CLI "Est. cost" overage invoice $ here — that is a different metric
    /// (bill-shaped, often only the overage portion) and is not comparable to other providers.
    static func kiroCostUSD(credits: Double) -> Double {
        max(0, credits) * kiroUSDPerCredit
    }
}
