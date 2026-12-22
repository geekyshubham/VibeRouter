import Foundation
import SwiftUI

/// What an account's row says first. One decision, used by the panel, the menu bar, Settings
/// and alerts, so an account can never look healthy in one place and broken in another.
enum AccountCondition: Equatable {
    case needsSignIn(String)
    case off
    case loading
    /// Nothing to show yet, and why.
    case failed(String)
    /// The last good numbers, which could not be renewed.
    case stale(String?)
    case ok
    /// Signed in, but this provider does not say how much is left.
    case noLimits

    static func of(
        _ account: AuthAccount,
        usage: ProviderUsageSnapshot?,
        signInReason: String? = nil
    ) -> AccountCondition {
        if account.isDisabled { return .off }
        if let signInReason { return .needsSignIn(signInReason) }
        if account.isExpired { return .needsSignIn("This sign-in has ended.") }
        guard let usage else { return .loading }
        let hasNumbers = !usage.windows.isEmpty || usage.subAccounts.contains { !$0.windows.isEmpty }
        if hasNumbers { return usage.isStale ? .stale(usage.lastError) : .ok }
        if usage.isRefreshing { return .loading }
        let subError = usage.subAccounts.compactMap(\.errorMessage).first
        if let error = usage.lastError ?? usage.errorMessage ?? subError, !error.isEmpty { return .failed(error) }
        return .noLimits
    }

    /// Order for equal or missing numbers: what needs the user comes first, what is off last.
    var rank: Int {
        switch self {
        case .needsSignIn: return 0
        case .ok, .stale: return 1
        case .failed: return 2
        case .loading, .noLimits: return 3
        case .off: return 4
        }
    }
}

struct AccountLimits: Identifiable {
    let account: AuthAccount
    let usage: ProviderUsageSnapshot?
    let condition: AccountCondition
    let now: Date

    var id: String { account.id }

    init(account: AuthAccount, usage: ProviderUsageSnapshot?, signInReason: String? = nil, now: Date = Date()) {
        self.account = account
        self.usage = usage
        self.now = now
        condition = .of(account, usage: usage, signInReason: signInReason)
    }

    /// Percent used of the limit that will stop this account first. Nil without numbers.
    var used: Double? {
        switch condition {
        case .off, .needsSignIn, .loading, .failed, .noLimits: return nil
        case .ok, .stale: return usage?.headlineUsedPercent(at: now)
        }
    }

    /// The limit `used` comes from.
    var mostUrgent: RateWindow? {
        guard let used, let usage else { return nil }
        let all = usage.windows + usage.subAccounts.flatMap(\.windows)
        return all.first { $0.used(at: now) == used }
    }

    /// Most urgent first: sign-ins to fix, then by percent used, then accounts without numbers.
    static func sorted(_ rows: [AccountLimits]) -> [AccountLimits] {
        rows.enumerated().sorted { a, b in
            let (l, r) = (a.element, b.element)
            if l.condition.rank != r.condition.rank { return l.condition.rank < r.condition.rank }
            if l.used != r.used { return (l.used ?? -1) > (r.used ?? -1) }
            return a.offset < b.offset
        }.map(\.element)
    }
}

extension RateWindow {
    /// A limit whose reset time has passed is empty again, even before the next refresh says so.
    func used(at now: Date) -> Double {
        if let resetsAt, resetsAt <= now { return 0 }
        return min(100, max(0, usedPercent))
    }

    /// "5-hour limit", "Weekly limit", or the provider's own label.
    func title(position: Int = 0) -> String {
        let raw = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty { return raw }
        guard let minutes = windowMinutes, minutes > 0 else { return position == 0 ? "Limit" : "Limit \(position + 1)" }
        switch minutes {
        case 10_080: return "Weekly"
        case 1_440: return "Daily"
        case 40_000...45_000: return "Monthly"
        case ..<60: return "\(minutes)-minute"
        case ..<2_880: return "\(minutes / 60)-hour"
        default: return "\(minutes / 1_440)-day"
        }
    }

    /// Worked out from the time when there is one: stored text goes on saying "in 2h" for ever.
    func resetText(now: Date) -> String? {
        if let resetsAt {
            return resetsAt <= now ? "Has reset since the last update" : DateText.reset(resetsAt, now: now)
        }
        return resetDescription.flatMap { $0.isEmpty ? nil : $0 }
    }

    func amountText(now: Date) -> String {
        let used = used(at: now)
        if displayStyle == .creditsRemaining, (totalValue ?? 0) > 0, resetsAt.map({ $0 > now }) ?? true { return primaryMetricText }
        return ResetCountdownFormatter.shortUsedRemaining(usedPercent: used)
    }
}

/// One way to write a moment, everywhere: "3:05 PM", "tomorrow 1:25 AM", "Fri 2:14 AM", "Jan 4, 5:30 AM".
enum DateText {
    static func moment(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        switch days {
        case 0: return time
        case 1: return "tomorrow \(time)"
        case -1: return "yesterday \(time)"
        case 2...6: return "\(date.formatted(.dateTime.weekday(.abbreviated))) \(time)"
        default: return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(time)"
        }
    }

    static func reset(_ date: Date, now: Date = Date()) -> String {
        "Resets \(ResetCountdownFormatter.countdown(until: date, now: now)) · \(moment(date, now: now))"
    }

    static func day(_ day: UsageDayKey) -> String {
        day.date()?.formatted(date: .abbreviated, time: .omitted) ?? day.value
    }
}

/// How old the numbers on screen are.
enum Freshness {
    static func text(updatedAt: Date?, now: Date) -> String {
        guard let updatedAt else { return "Not updated yet" }
        return "Updated \(age(updatedAt, now: now))"
    }

    static func age(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        if minutes < 1_440 { return minutes < 120 ? "1 hour ago" : "\(minutes / 60) hours ago" }
        return minutes < 2_880 ? "yesterday" : "\(minutes / 1_440) days ago"
    }

    /// The oldest good reading among accounts that should have one, so the header never
    /// claims more than its worst row.
    static func oldest(_ rows: [AccountLimits]) -> Date? {
        rows.filter { $0.used != nil }.compactMap { row -> Date? in row.usage?.updatedAt }.min()
    }
}

/// Provider cards in the order the panel shows them.
enum ProviderOrder {
    static func arrange(
        _ groups: [(type: ServiceType, rows: [AccountLimits])],
        order: [String],
        hidden: Set<String>
    ) -> [(type: ServiceType, rows: [AccountLimits])] {
        let shown = groups.filter { !$0.rows.isEmpty && !hidden.contains($0.type.rawValue) }
            .map { (type: $0.type, rows: AccountLimits.sorted($0.rows)) }
        return shown.enumerated().sorted { a, b in
            let (l, r) = (a.element, b.element)
            if !order.isEmpty {
                let li = order.firstIndex(of: l.type.rawValue) ?? .max
                let ri = order.firstIndex(of: r.type.rawValue) ?? .max
                if li != ri { return li < ri }
            }
            let (lt, rt) = (l.rows[0], r.rows[0])
            if lt.condition.rank != rt.condition.rank { return lt.condition.rank < rt.condition.rank }
            if lt.used != rt.used { return (lt.used ?? -1) > (rt.used ?? -1) }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// The accounts every surface shows, so the panel, the menu bar and alerts always agree.
@MainActor
enum VisibleAccounts {
    static func groups(_ auth: AuthManager, _ usage: UsageStore, now: Date = Date()) -> [(type: ServiceType, rows: [AccountLimits])] {
        ProviderOrder.arrange(
            ServiceType.allCases.map { type in
                (type: type, rows: auth.accounts(for: type).map {
                    AccountLimits(account: $0, usage: usage.snapshot(for: $0), signInReason: AccountHealth.needsSignInReason($0.id), now: now)
                })
            },
            order: AppSettings.shared.providerOrder, hidden: AppSettings.shared.hiddenProviders
        )
    }

    static func rows(_ auth: AuthManager, _ usage: UsageStore, now: Date = Date()) -> [AccountLimits] {
        groups(auth, usage, now: now).flatMap(\.rows)
    }
}

extension AccountCondition {
    /// Never green for an account that is failing.
    func dotColor(used: Double?) -> Color {
        switch self {
        case .needsSignIn, .failed: return MenuBarDesign.warning
        case .off, .loading, .stale, .noLimits: return Palette.textMuted
        case .ok: return MenuBarDesign.usageTint(remainingPercent: 100 - (used ?? 0))
        }
    }

    var spokenStatus: String {
        switch self {
        case .needsSignIn: return "Needs you to sign in again"
        case .failed: return "Could not read limits"
        case .stale: return "Showing earlier numbers"
        case .off: return "Turned off"
        case .loading: return "Loading"
        case .noLimits: return "Signed in"
        case .ok: return "Working"
        }
    }
}
