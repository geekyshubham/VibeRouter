import Foundation

/// How a quota row should be presented in the UI.
enum QuotaDisplayStyle: String, Codable, Equatable {
    /// Default for Codex/Claude/Antigravity — percent used/left.
    case percent
    /// Absolute credits/units remaining (Kiro, Grok credits, prepaid pools).
    case creditsRemaining
}

struct RateWindow: Codable, Equatable {
    let usedPercent: Double
    let windowMinutes: Int?
    let resetsAt: Date?
    /// Text for a row without a reset date, such as a spend line.
    let note: String?
    /// Human-readable title such as "Claude Opus", "5-hour", or "Premium".
    let label: String?
    /// Absolute remaining amount when the provider exposes credits/units.
    let remainingValue: Double?
    /// Absolute total/limit when known.
    let totalValue: Double?
    /// Unit label for absolute values, e.g. "credits".
    let unitLabel: String?
    let displayStyle: QuotaDisplayStyle

    init(
        usedPercent: Double,
        windowMinutes: Int? = nil,
        resetsAt: Date? = nil,
        resetDescription: String? = nil,
        label: String? = nil,
        remainingValue: Double? = nil,
        totalValue: Double? = nil,
        unitLabel: String? = nil,
        displayStyle: QuotaDisplayStyle = .percent
    ) {
        self.usedPercent = usedPercent
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
        self.note = resetDescription
        self.label = label
        self.remainingValue = remainingValue
        self.totalValue = totalValue
        self.unitLabel = unitLabel
        self.displayStyle = displayStyle
    }

    /// A row the provider sent without a percentage we understand. It must never reach a view as
    /// 0% or 100%, so `ProviderUsageSnapshot` drops it and names it in `lastError`.
    static func unreadable(label: String) -> RateWindow {
        RateWindow(usedPercent: .nan, label: label)
    }

    var isUnreadable: Bool { usedPercent.isNaN }

    var remainingPercent: Double {
        max(0, 100 - usedPercent)
    }

    /// The reset date has passed since the last check, so `usedPercent` describes the old period.
    func hasReset(at now: Date = Date()) -> Bool {
        resetsAt.map { $0 <= now } ?? false
    }

    func usedPercent(at now: Date) -> Double {
        hasReset(at: now) ? 0 : usedPercent
    }

    /// Worked out when it is drawn: a countdown stored with the check kept saying "in 2h" for as
    /// long as the provider could not be reached.
    func resetText(at now: Date = Date()) -> String? {
        guard let resetsAt else { return note }
        return hasReset(at: now) ? "Reset since the last check" : ResetCountdownFormatter.resetLine(for: resetsAt, now: now)
    }

    var resetDescription: String? { resetText() }

    var windowLabel: String {
        if let minutes = windowMinutes, minutes > 0 {
            if minutes < 120 { return "\(minutes)m" }
            if minutes < 2880 { return "\(minutes / 60)h" }
            return "\(minutes / 1440)d"
        }
        return ""
    }

    /// Gemini 4 Argon's own weekly pool (paid Google AI Pro). Exhausting it leaves Gemini and Claude usable.
    var isArgonPool: Bool {
        (label ?? "").lowercased().contains("argon")
    }

    /// Google's own models in a Cloud Code account, apart from Argon.
    var isGooglePool: Bool {
        guard !isArgonPool else { return false }
        let name = (label ?? "").lowercased()
        return name.contains("gemini") || name.contains("google")
    }

    /// Prefer an explicit label, otherwise fall back to the window duration.
    var displayTitle: String {
        if let label, !label.isEmpty { return label }
        return windowLabel
    }

    /// Primary headline for the quota row (percent or absolute credits).
    var primaryMetricText: String {
        switch displayStyle {
        case .creditsRemaining:
            if let remaining = remainingValue {
                let unit = unitLabel ?? "credits"
                let amount: (Double) -> String = unit == Self.usdUnit ? UsageNumberFormatter.usd : formatAmount
                if let total = totalValue, total > 0 {
                    let used = max(0, total - remaining)
                    return "\(amount(used)) used of \(amount(total)) · \(amount(remaining)) left"
                }
                return unit == Self.usdUnit ? "\(amount(remaining)) left" : "\(amount(remaining)) \(unit) left"
            }
            fallthrough
        case .percent:
            let used = usedPercent
            let remaining = remainingPercent
            let usedText = (used > 0 && used < 1) ? "<1% used" : "\(Int(used.rounded()))% used"
            let leftText = (remaining > 0 && remaining < 1) ? "<1% left" : "\(Int(remaining.rounded()))% left"
            return "\(usedText) · \(leftText)"
        }
    }

    static let usdUnit = "USD"
    static let extraUsageLabel = "Extra usage"

    /// Running out of these does not stop the account, so they never set its headline.
    var isOptional: Bool { isArgonPool || label == Self.extraUsageLabel }

    private func formatAmount(_ value: Double) -> String {
        let whole = abs(value.rounded() - value) < 0.001
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        // Kiro Power burns fractional credits out of 10,000 — keep 1,154.25, not 1,154.3.
        let digits = whole ? 0 : 2
        formatter.minimumFractionDigits = digits
        formatter.maximumFractionDigits = digits
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }
}

/// One ChatGPT workspace / subscription under a single OAuth login (e.g. Go vs Team).
struct ProviderUsageSubAccount: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let planType: String?
    let windows: [RateWindow]
    let errorMessage: String?
}

struct ProviderUsageIdentity: Codable, Equatable {
    let accountEmail: String?
    let accountOrganization: String?
    let loginMethod: String?
}

struct ProviderUsagePayload: Codable, Equatable {
    let primary: RateWindow?
    let secondary: RateWindow?
    let tertiary: RateWindow?
    let updatedAt: Date?
    let identity: ProviderUsageIdentity?
    let accountEmail: String?
}

/// Manual rate-limit reset bank shared across providers
/// (ChatGPT/Codex "Full reset" credits, SuperGrok one-time usage resets, …).
struct RateLimitResetBank: Codable, Equatable {
    /// Still-usable resets (available and not expired).
    let availableCount: Int
    /// Soonest expiry among available resets, if any.
    let nextExpiresAt: Date?
    /// Product title e.g. "Full reset (Weekly + 5 hr)".
    let sampleTitle: String?
    /// Whether VibeRouter can redeem/consume a reset programmatically.
    let canRedeem: Bool
    /// Claude told this OAuth login the saved grant is only on claude.ai.
    let surfaceOnly: Bool

    init(
        availableCount: Int,
        nextExpiresAt: Date? = nil,
        sampleTitle: String? = nil,
        canRedeem: Bool = true,
        surfaceOnly: Bool = false
    ) {
        self.availableCount = availableCount
        self.nextExpiresAt = nextExpiresAt
        self.sampleTitle = sampleTitle
        self.canRedeem = canRedeem
        self.surfaceOnly = surfaceOnly
    }

    var summaryLine: String {
        if surfaceOnly {
            return "Reset for free is on claude.ai"
        }
        if availableCount <= 0 {
            return "No rate-limit resets left"
        }
        let noun = availableCount == 1 ? "reset" : "resets"
        var line = "\(availableCount) rate-limit \(noun) left"
        if let nextExpiresAt {
            line += " · next expires \(ResetCountdownFormatter.shortDate(nextExpiresAt))"
        }
        return line
    }
}

/// Back-compat alias — the bank is no longer Codex-only (Grok ships one too).
typealias CodexRateLimitResetCredits = RateLimitResetBank

struct ProviderUsageSnapshot: Equatable, Identifiable {
    let id: String
    let providerID: String
    let source: String?
    /// Ordered quota rows shown in the UI (most important first).
    let windows: [RateWindow]
    /// Multi-subscription rows (ChatGPT Go + Team/Enterprise under one login).
    let subAccounts: [ProviderUsageSubAccount]
    let accountEmail: String?
    /// Raw plan token such as "go", "team", "enterprise".
    let planType: String?
    /// Pretty plan / workspace label for the primary row.
    let planLabel: String?
    /// Manual rate-limit reset inventory (ChatGPT/Codex, SuperGrok, …).
    let rateLimitResets: RateLimitResetBank?
    /// When the shown limits were read. Nil until the first successful check.
    let updatedAt: Date?
    let errorMessage: String?
    let isRefreshing: Bool
    /// The last check failed and these are the limits from `updatedAt`.
    let isStale: Bool

    /// Why the last check failed, or which limits it could not read.
    var lastError: String? { errorMessage }
    var hasLimits: Bool { !windows.isEmpty || subAccounts.contains { !$0.windows.isEmpty } }

    var primary: RateWindow? { windows.first }
    var secondary: RateWindow? { windows.count > 1 ? windows[1] : nil }
    var tertiary: RateWindow? { windows.count > 2 ? windows[2] : nil }

    /// Cloud Code pools (Gemini vs Claude/GPT) are independent, so one exhausted pool must not read as "0% left".
    var hasIndependentQuotaPools: Bool {
        providerID == ServiceType.antigravity.rawValue || providerID == ServiceType.gemini.rawValue
    }

    /// Outside badge. One pool: worst window. Cloud Code: Google weekly, so a full
    /// Claude pool does not read as 100% while Gemini weekly is still open.
    func headlineUsedPercent(at now: Date = Date()) -> Double? {
        func used(_ window: RateWindow) -> Double { window.usedPercent(at: now) }
        let all = windows + subAccounts.flatMap(\.windows)
        guard !all.isEmpty else { return nil }
        if hasIndependentQuotaPools, let google = Self.googleWeeklyUsedPercent(in: all, used: used) {
            return google
        }
        guard hasIndependentQuotaPools else { return all.filter { $0.label != RateWindow.extraUsageLabel }.map(used).max() }
        let poolPeaks = subAccounts.isEmpty
            ? windows.map(used)
            : subAccounts.compactMap { $0.windows.map(used).max() }
        return poolPeaks.min() ?? all.map(used).max()
    }

    /// The limit this account hits first: the fullest one, and of equally full ones the one that
    /// stays full longest. Nil when no limit is known.
    func mostUrgentWindow(at now: Date = Date()) -> RateWindow? {
        let all = (windows + subAccounts.flatMap(\.windows)).filter { !$0.isOptional }
        return all.max { a, b in
            let (usedA, usedB) = (a.usedPercent(at: now), b.usedPercent(at: now))
            if usedA != usedB { return usedA < usedB }
            return (a.resetsAt ?? .distantPast) < (b.resetsAt ?? .distantPast)
        }
    }

    /// Gemini/Google weekly row. `nil` when the snapshot has no such window.
    private static func googleWeeklyUsedPercent(
        in windows: [RateWindow],
        used: (RateWindow) -> Double
    ) -> Double? {
        let weekly = windows.filter { window in
            window.isGooglePool
                && (window.windowMinutes == 10_080 || (window.label ?? "").lowercased().contains("weekly"))
        }
        guard !weekly.isEmpty else { return nil }
        return weekly.map(used).max()
    }

    init(
        id: String,
        providerID: String,
        source: String? = nil,
        windows: [RateWindow] = [],
        subAccounts: [ProviderUsageSubAccount] = [],
        accountEmail: String? = nil,
        planType: String? = nil,
        planLabel: String? = nil,
        rateLimitResets: RateLimitResetBank? = nil,
        updatedAt: Date? = nil,
        errorMessage: String? = nil,
        isRefreshing: Bool = false,
        isStale: Bool = false
    ) {
        self.id = id
        self.providerID = providerID
        self.source = source
        var unreadable: [String] = []
        func readable(_ all: [RateWindow]) -> [RateWindow] {
            for window in all where window.isUnreadable && !unreadable.contains(window.displayTitle) {
                unreadable.append(window.displayTitle)
            }
            return all.filter { !$0.isUnreadable }
        }
        self.windows = readable(windows)
        self.subAccounts = subAccounts.map { sub in
            guard sub.windows.contains(where: \.isUnreadable) else { return sub }
            return ProviderUsageSubAccount(id: sub.id, title: sub.title, subtitle: sub.subtitle, planType: sub.planType,
                                           windows: readable(sub.windows), errorMessage: sub.errorMessage)
        }
        self.accountEmail = accountEmail
        self.planType = planType
        self.planLabel = planLabel
        self.rateLimitResets = rateLimitResets
        self.updatedAt = updatedAt
        self.errorMessage = errorMessage ?? (unreadable.isEmpty ? nil
            : "Could not read: \(unreadable.joined(separator: ", ")). If this stays, update VibeRouter.")
        self.isRefreshing = isRefreshing
        self.isStale = isStale
    }

    /// The same limits in a different check state. The one place that copies a snapshot, so a new
    /// field cannot get lost on the way to a view.
    func with(
        accountEmail: String?? = nil,
        errorMessage: String?? = nil,
        isRefreshing: Bool = false,
        isStale: Bool? = nil
    ) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(
            id: id, providerID: providerID, source: source, windows: windows, subAccounts: subAccounts,
            accountEmail: accountEmail ?? self.accountEmail, planType: planType, planLabel: planLabel,
            rateLimitResets: rateLimitResets, updatedAt: updatedAt,
            errorMessage: errorMessage ?? self.errorMessage,
            isRefreshing: isRefreshing, isStale: isStale ?? self.isStale
        )
    }

    /// Back-compat constructor used by existing call sites during migration.
    init(
        id: String,
        providerID: String,
        source: String?,
        primary: RateWindow?,
        secondary: RateWindow?,
        tertiary: RateWindow?,
        accountEmail: String?,
        updatedAt: Date?,
        errorMessage: String?,
        isRefreshing: Bool
    ) {
        self.init(
            id: id,
            providerID: providerID,
            source: source,
            windows: [primary, secondary, tertiary].compactMap { $0 },
            subAccounts: [],
            accountEmail: accountEmail,
            planType: nil,
            planLabel: nil,
            rateLimitResets: nil,
            updatedAt: updatedAt,
            errorMessage: errorMessage,
            isRefreshing: isRefreshing
        )
    }

    static func empty(
        authAccountID: String,
        providerID: String,
        accountEmail: String? = nil,
        error: String? = nil,
        refreshing: Bool = false
    ) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(
            id: authAccountID,
            providerID: providerID,
            source: nil,
            windows: [],
            subAccounts: [],
            accountEmail: accountEmail,
            planType: nil,
            planLabel: nil,
            rateLimitResets: nil,
            updatedAt: nil,
            errorMessage: error,
            isRefreshing: refreshing
        )
    }
}

struct ProviderCostSnapshot: Equatable, Identifiable {
    let id: String
    let providerID: String
    /// Session ("today") volume in `volumeUnit` (tokens or millicredits for credits).
    let sessionTokens: Int
    let sessionCostUSD: Double?
    /// Volume over the user's analytics window in `volumeUnit`. The window is
    /// `AnalyticsOverview.historyDays` long, not always 30 days, whatever the name says.
    let last30DaysTokens: Int
    let last30DaysCostUSD: Double?
    /// Top models by volume (analytics window).
    let models: [ModelTokenUsage]
    /// Unit for session/last30Days volume fields.
    let volumeUnit: UsageVolumeUnit
    let updatedAt: Date?
    /// Low end of `estimatedTokens30d` when the estimate is a range (Kiro CLI: first turns from 0%).
    let estimatedTokensLowerBound30d: Int?
    /// What is missing from these figures and what to do about it, for display beside them.
    var notice: String? = nil

    init(
        id: String,
        providerID: String,
        sessionTokens: Int,
        sessionCostUSD: Double?,
        last30DaysTokens: Int,
        last30DaysCostUSD: Double?,
        models: [ModelTokenUsage] = [],
        volumeUnit: UsageVolumeUnit = .tokens,
        updatedAt: Date?,
        estimatedTokensLowerBound30d: Int? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.sessionTokens = sessionTokens
        self.sessionCostUSD = sessionCostUSD
        self.last30DaysTokens = last30DaysTokens
        self.last30DaysCostUSD = last30DaysCostUSD
        self.models = models
        self.volumeUnit = volumeUnit
        self.updatedAt = updatedAt
        self.estimatedTokensLowerBound30d = estimatedTokensLowerBound30d
    }

    /// Estimated-token volume in the window: the headline itself for estimate-only providers,
    /// otherwise the estimate rows listed beside exact tokens or credits (Grok, Kiro).
    var estimatedTokens30d: Int {
        if volumeUnit == .estimatedTokens { return last30DaysTokens }
        return models.filter { $0.volumeUnit == .estimatedTokens }.reduce(0) { $0 + $1.totalTokens }
    }

    /// Exact or billed cost; estimate-only providers contribute nothing here.
    var exactCostUSD30d: Double { volumeUnit == .estimatedTokens ? 0 : last30DaysCostUSD ?? 0 }
    var exactCostUSDSession: Double { volumeUnit == .estimatedTokens ? 0 : sessionCostUSD ?? 0 }

    /// Cost of estimate-only usage: the headline of estimate providers, else their estimate rows (Grok signals).
    var estimatedCostUSD30d: Double {
        if volumeUnit == .estimatedTokens { return last30DaysCostUSD ?? 0 }
        return models.filter { $0.volumeUnit == .estimatedTokens }.reduce(0) { $0 + $1.estimatedCostUSD }
    }
    var estimatedCostUSDSession: Double { volumeUnit == .estimatedTokens ? sessionCostUSD ?? 0 : 0 }
}

struct AnalyticsOverview: Equatable {
    /// Exact tokens only; estimates are reported in `estimatedTokens30d`.
    let totalTokens30d: Int
    let totalCostUSD30d: Double
    let totalTokensSession: Int
    let totalCostUSDSession: Double
    let byProvider: [ProviderCostSnapshot]
    /// Exact-token and credit rows ranked by cost.
    let topModels: [ModelTokenUsage]
    let generatedAt: Date
    var estimatedTokens30d: Int = 0
    var estimatedTokensSession: Int = 0
    /// Estimated-token rows ranked by volume, since most carry no cost.
    var topEstimatedModels: [ModelTokenUsage] = []
    /// Cost of estimate-only usage, kept out of `totalCostUSD30d`.
    var estimatedCostUSD30d: Double = 0
    var estimatedCostUSDSession: Double = 0
    /// Days the `…30d` figures really cover, today included.
    var historyDays: Int = 30

    /// "Last 7 days", for labels that used to say "30 days" whatever the setting was.
    var periodLabel: String { Self.periodLabel(days: historyDays) }

    static func periodLabel(days: Int) -> String {
        days <= 1 ? "Today" : "Last \(days) days"
    }
}

enum ChatGPTPlanFormatter {
    /// Rank paid plans so we never demote Enterprise/Team to JWT "go".
    private static let planRank: [String: Int] = [
        "enterprise": 100,
        "enterprise_cbp_usage_based": 95,
        "enterprise_cbp_automation": 95,
        "ent26": 95,
        "hc_consumption": 95,
        "law": 95,
        "finserv": 95,
        "business": 90,
        "self_serve_business_prolite": 84,
        "self_serve_business_usage_based": 82,
        "team": 80,
        "edu_pro": 74,
        "edu_plus": 73,
        "sci_plus": 72,
        "sci": 71,
        "edu": 70,
        "education": 70,
        "promax": 65,
        "pro": 60,
        "prolite": 55,
        "pro_lite": 55,
        "plus": 50,
        "go": 40,
        "free": 10,
        "api_key": 5,
        "api-key": 5,
    ]

    /// Canonical plan token (enterprise, plus, go, …).
    static func normalizePlanType(
        _ raw: String?,
        structure: String? = nil,
        workspaceName: String? = nil
    ) -> String? {
        guard var plan = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !plan.isEmpty else {
            return inferFromWorkspace(structure: structure, workspaceName: workspaceName)
        }
        plan = plan.lowercased()
            .replacingOccurrences(of: "chatgpt_", with: "")
            .replacingOccurrences(of: "chatgpt-", with: "")
            .replacingOccurrences(of: " ", with: "_")

        // Common aliases from JWT / memberships / usage payloads.
        switch plan {
        case "chatgptplus", "chatgpt_plus", "plus_plan", "plus-plan": plan = "plus"
        case "chatgptpro", "chatgpt_pro", "pro20", "pro_20", "pro-20x", "pro20x": plan = "pro"
        case "pro5", "pro_5", "pro-5x", "pro5x", "prolite", "pro-lite": plan = "prolite"
        case "chatgptteam", "chatgpt_team", "team_plan": plan = "team"
        case "pro-max", "pro_max": plan = "promax"
        case "chatgptenterprise", "chatgpt_enterprise", "enterprise_plan", "ent", "hc": plan = "enterprise"
        case "chatgptbusiness", "chatgpt_business": plan = "team"
        case "chatgptgo", "chatgpt_go", "go_plan": plan = "go"
        case "self_serve_business", "self-serve-business": plan = "team"
        default: break
        }

        // Workspace seats often still ship JWT plan_type=go for personal default account.
        // Prefer structure / name signals when raw plan looks too weak.
        if let inferred = inferFromWorkspace(structure: structure, workspaceName: workspaceName) {
            return higherPlan(plan, inferred)
        }
        return plan
    }

    /// Prefer the highest-signal plan among usage payload, membership, and JWT.
    static func preferredPlanType(
        usagePlan: String?,
        membershipPlan: String?,
        jwtPlan: String?,
        structure: String? = nil,
        workspaceName: String? = nil
    ) -> String? {
        let candidates = [
            normalizePlanType(usagePlan, structure: structure, workspaceName: workspaceName),
            normalizePlanType(membershipPlan, structure: structure, workspaceName: workspaceName),
            normalizePlanType(jwtPlan, structure: structure, workspaceName: workspaceName),
        ].compactMap { $0 }

        guard !candidates.isEmpty else {
            return inferFromWorkspace(structure: structure, workspaceName: workspaceName)
        }
        return candidates.max { rank(of: $0) < rank(of: $1) }
    }

    /// Human-readable plan names, as Codex itself shows them. Two ids say something else than they
    /// read: "team" is the plan now called Business, and "business" is an Enterprise plan.
    static func displayName(for planType: String?) -> String? {
        guard let normalized = normalizePlanType(planType) else { return nil }
        switch normalized {
        case "go": return "ChatGPT Go"
        case "plus": return "ChatGPT Plus"
        case "pro": return "ChatGPT Pro 200"
        case "prolite": return "ChatGPT Pro 100"
        case "promax": return "ChatGPT Pro 500"
        case "team", "self_serve_business_usage_based": return "ChatGPT Business"
        case "self_serve_business_prolite": return "ChatGPT Business Premium"
        case "enterprise_cbp_automation": return "ChatGPT Enterprise (Automation)"
        case "enterprise", "business", "enterprise_cbp_usage_based", "ent26", "hc_consumption", "law", "finserv":
            return "ChatGPT Enterprise"
        case "free": return "ChatGPT Free"
        case "edu", "education": return "ChatGPT Edu"
        case "edu_plus": return "ChatGPT Edu Plus"
        case "edu_pro": return "ChatGPT Edu Pro"
        case "sci": return "ChatGPT Academic Researchers"
        case "sci_plus": return "ChatGPT Academic Researchers Plus"
        case "api_key", "api-key": return "API Key"
        default:
            return normalized
                .replacingOccurrences(of: "_", with: " ")
                .split(separator: " ")
                .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
                .joined(separator: " ")
        }
    }

    static func subscriptionTitle(planType: String?, workspaceName: String?, structure: String?) -> String {
        let normalized = preferredPlanType(
            usagePlan: planType,
            membershipPlan: nil,
            jwtPlan: nil,
            structure: structure,
            workspaceName: workspaceName
        )
        let plan = displayName(for: normalized) ?? "ChatGPT"
        if let workspaceName, !workspaceName.isEmpty {
            // Avoid "ChatGPT Go · Acme Enterprise" when name already signals tier.
            return "\(plan) · \(workspaceName)"
        }
        if let structure, structure.lowercased() == "workspace" {
            return "\(plan) (workspace)"
        }
        if let structure, structure.lowercased() == "personal" {
            return "\(plan) (personal)"
        }
        return plan
    }

    private static func rank(of plan: String) -> Int {
        planRank[plan.lowercased()] ?? 20
    }

    private static func higherPlan(_ a: String, _ b: String) -> String {
        rank(of: a) >= rank(of: b) ? a : b
    }

    private static func inferFromWorkspace(structure: String?, workspaceName: String?) -> String? {
        let blob = [structure, workspaceName]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        guard !blob.isEmpty else { return nil }
        if blob.contains("enterprise") { return "enterprise" }
        if blob.contains("business") { return "team" }
        if blob.contains("team") || blob.contains("workspace") { return "team" }
        if blob.contains("education") || blob.contains("edu") { return "edu" }
        if blob.contains("plus") { return "plus" }
        return nil
    }
}

enum AnalyticsEngine {
    static func overview(
        from costs: [ProviderCostSnapshot],
        historyDays: Int = AppSettings.shared.analyticsHistoryDays,
        now: Date = Date()
    ) -> AnalyticsOverview {
        // Exact tokens and estimates are totalled apart; Kiro credits never join either.
        let exact = costs.filter { $0.volumeUnit == .tokens }
        let totalTokens30d = exact.reduce(0) { $0 + $1.last30DaysTokens }
        let totalCost30d = costs.reduce(0.0) { $0 + $1.exactCostUSD30d }
        let totalTokensSession = exact.reduce(0) { $0 + $1.sessionTokens }
        let totalCostSession = costs.reduce(0.0) { $0 + $1.exactCostUSDSession }
        let estimatedTokens30d = costs.reduce(0) { $0 + $1.estimatedTokens30d }
        let estimatedTokensSession = costs.filter { $0.volumeUnit == .estimatedTokens }.reduce(0) { $0 + $1.sessionTokens }

        var modelMerge: [String: (ModelTokenUsage, String)] = [:]
        for cost in costs {
            for model in cost.models {
                // Namespace credit/est models so they never merge with real token rows.
                let mergeKey: String = {
                    switch model.volumeUnit {
                    case .tokens: return model.model
                    case .credits: return "\(cost.providerID):credits:\(model.model)"
                    case .estimatedTokens: return "\(cost.providerID):est:\(model.model)"
                    }
                }()
                if let existing = modelMerge[mergeKey] {
                    // Only merge when units match.
                    guard existing.0.volumeUnit == model.volumeUnit else {
                        continue
                    }
                    let merged = ModelTokenUsage(
                        model: model.model,
                        inputTokens: existing.0.inputTokens + model.inputTokens,
                        outputTokens: existing.0.outputTokens + model.outputTokens,
                        cacheReadTokens: existing.0.cacheReadTokens + model.cacheReadTokens,
                        cacheWriteTokens: existing.0.cacheWriteTokens + model.cacheWriteTokens,
                        totalTokens: existing.0.totalTokens + model.totalTokens,
                        estimatedCostUSD: existing.0.estimatedCostUSD + model.estimatedCostUSD,
                        requestCount: existing.0.requestCount + model.requestCount,
                        volumeUnit: model.volumeUnit,
                        estimateBasis: existing.0.estimateBasis ?? model.estimateBasis
                    )
                    modelMerge[mergeKey] = (merged, existing.1)
                } else {
                    modelMerge[mergeKey] = (model, cost.providerID)
                }
            }
        }

        // Rank primarily by API-equivalent $ when present; fall back to unit-local volume.
        let merged = modelMerge.values.map(\.0)
        let topModels = merged
            .filter { $0.volumeUnit != .estimatedTokens }
            .sorted {
                if $0.estimatedCostUSD != $1.estimatedCostUSD {
                    return $0.estimatedCostUSD > $1.estimatedCostUSD
                }
                return $0.totalTokens > $1.totalTokens
            }
            .prefix(12)
        let topEstimated = merged
            .filter { $0.volumeUnit == .estimatedTokens }
            .sorted { $0.totalTokens != $1.totalTokens ? $0.totalTokens > $1.totalTokens : $0.model < $1.model }
            .prefix(8)

        return AnalyticsOverview(
            totalTokens30d: totalTokens30d,
            totalCostUSD30d: totalCost30d,
            totalTokensSession: totalTokensSession,
            totalCostUSDSession: totalCostSession,
            byProvider: costs.sorted { ($0.last30DaysCostUSD ?? 0) > ($1.last30DaysCostUSD ?? 0) },
            topModels: Array(topModels),
            generatedAt: now,
            estimatedTokens30d: estimatedTokens30d,
            estimatedTokensSession: estimatedTokensSession,
            topEstimatedModels: Array(topEstimated),
            estimatedCostUSD30d: costs.reduce(0.0) { $0 + $1.estimatedCostUSD30d },
            estimatedCostUSDSession: costs.reduce(0.0) { $0 + $1.estimatedCostUSDSession },
            historyDays: historyDays
        )
    }
}

extension ServiceType {
    var usageProviderID: String? {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .gemini: return "gemini"
        case .copilot: return "copilot"
        case .antigravity: return "antigravity"
        case .kimi: return "kimi"
        case .kiro: return "kiro"
        case .grok: return "grok"
        case .zai: return "zai"
        case .cursor: return "cursor"
        case .codebuddy: return "codebuddy"
        case .codebuddyCN: return "codebuddy-cn"
        case .gitlab: return "gitlab"
        case .kilo: return "kilo"
        case .windsurf: return "windsurf"
        case .qoder: return "qoder"
        case .trae: return "trae"
        case .zed: return "zed"
        case .opencodeGo: return ProviderCatalog.openCodeGoProviderName
        case .experientialLabs: return ProviderCatalog.experientialLabsProviderName
        case .qwen: return nil
        }
    }
}
