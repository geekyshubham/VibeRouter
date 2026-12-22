import Foundation

extension Notification.Name {
    /// An account is nearly used up and another one has room. `userInfo`: `account: AuthAccount`
    /// (the one to switch to) and `reason: String` (a sentence for the user).
    static let accountSwitchSuggested = Notification.Name("VibeRouterAccountSwitchSuggested")
}

/// Watches the Antigravity accounts' limits.
///
/// Requests through VibeRouter already move to the next account by themselves. This is about the
/// Antigravity app: when the account it uses runs low, VibeRouter suggests another one, once per
/// reset period. It switches by itself only when the user turned that on, and even then it asks the
/// app to quit and never forces it.
enum AntigravityAutoRouter {
    /// Peak used% across summary + detail windows for one snapshot, ignoring the Argon-only pool.
    static func peakUsed(_ snapshot: ProviderUsageSnapshot?) -> Double? {
        guard let snapshot else { return nil }
        let windows = (snapshot.windows + snapshot.subAccounts.flatMap(\.windows)).filter { !$0.isArgonPool }
        guard !windows.isEmpty else { return nil }
        return windows.map(\.usedPercent).max()
    }

    /// True when the account should no longer receive traffic.
    static func isExhausted(
        snapshot: ProviderUsageSnapshot?,
        threshold: Double = AppSettings.shared.antigravityExhaustionThreshold
    ) -> Bool {
        if let peak = peakUsed(snapshot), peak >= threshold { return true }
        let msg = (snapshot?.errorMessage ?? "").lowercased()
        if msg.isEmpty { return false }
        return msg.contains("exhaust")
            || msg.contains("quota")
            || msg.contains("rate limit")
            || msg.contains("rate-limit")
            || msg.contains("429")
            || msg.contains("resource_exhausted")
    }

    /// Settings order, skipping disabled/expired/exhausted.
    /// Returns the account the proxy *and* the native IDE should use next.
    static func nextHealthy(
        accounts: [AuthAccount],
        usageForAccount: (AuthAccount) -> ProviderUsageSnapshot?,
        threshold: Double = AppSettings.shared.antigravityExhaustionThreshold
    ) -> AuthAccount? {
        for account in accounts {
            if account.isDisabled || account.isExpired { continue }
            if isExhausted(snapshot: usageForAccount(account), threshold: threshold) { continue }
            return account
        }
        return nil
    }

    /// All exhausted accounts in fill order (for status UI / logging).
    static func exhaustedAccounts(
        accounts: [AuthAccount],
        usageForAccount: (AuthAccount) -> ProviderUsageSnapshot?,
        threshold: Double = AppSettings.shared.antigravityExhaustionThreshold
    ) -> [AuthAccount] {
        accounts.filter { account in
            !account.isDisabled && !account.isExpired
                && isExhausted(snapshot: usageForAccount(account), threshold: threshold)
        }
    }

    /// One-line health summary, e.g. "3/5 ready · next: a@gmail.com".
    static func healthLine(
        accounts: [AuthAccount],
        usageForAccount: (AuthAccount) -> ProviderUsageSnapshot?,
        threshold: Double = AppSettings.shared.antigravityExhaustionThreshold
    ) -> String {
        let active = accounts.filter { !$0.isDisabled && !$0.isExpired }
        guard !active.isEmpty else { return "No active Antigravity accounts" }
        let healthy = active.filter {
            !isExhausted(snapshot: usageForAccount($0), threshold: threshold)
        }
        if healthy.count == active.count {
            return "\(healthy.count)/\(active.count) ready"
        }
        if let next = healthy.first {
            return "\(healthy.count)/\(active.count) ready · next: \(next.baseDisplayName)"
        }
        return "All \(active.count) accounts are used up. Add another account or wait for a reset."
    }

    // MARK: - Manual choice

    private static let manualChoiceKey = "antigravity.manualChoiceAccountID"

    /// The account the user last switched the IDE to by hand. Shared through
    /// `UserDefaults` so a switch from the `viberouter` command counts too.
    static var manualChoiceAccountID: String? {
        get { UserDefaults.standard.string(forKey: manualChoiceKey) }
        set { UserDefaults.standard.set(newValue, forKey: manualChoiceKey) }
    }

    /// Record a switch the user made, so auto-switch does not undo it.
    static func noteManualSwitch(to account: AuthAccount) {
        guard account.type == .antigravity else { return }
        manualChoiceAccountID = account.id
    }

    /// Auto-switch must not undo a switch the user just made. The chosen account
    /// is left alone until a finished quota sweep shows it healthy; after that it
    /// fails over like any other account once it runs out.
    /// Returns true when the current account is the user's choice and must stay.
    static func keepsManualChoice(
        current: AuthAccount,
        snapshot: ProviderUsageSnapshot?,
        threshold: Double
    ) -> Bool {
        guard let chosen = manualChoiceAccountID else { return false }
        guard chosen == current.id else {
            // The IDE moved to another account since; that choice no longer applies.
            manualChoiceAccountID = nil
            return false
        }
        if let snapshot, !snapshot.isRefreshing, !isExhausted(snapshot: snapshot, threshold: threshold) {
            manualChoiceAccountID = nil
        }
        return true
    }

    // MARK: - Suggesting

    /// Off unless the user turned it on. Read here because an unset value must never mean yes.
    static var switchesAutomatically: Bool { UserDefaults.standard.bool(forKey: "ultra.antigravityAutoSwitchEnabled") }

    private static let suggestedKey = "antigravity.suggestedUntil"

    /// True once per account until its limits reset, so a dismissed suggestion does not come back.
    static func shouldSuggest(leaving current: AuthAccount, snapshot: ProviderUsageSnapshot?, threshold: Double,
                              now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        var until = (defaults.dictionary(forKey: suggestedKey) as? [String: Double] ?? [:])
            .filter { $0.value > now.timeIntervalSince1970 }
        guard until[current.id] == nil else { return false }
        let windows = ((snapshot?.windows ?? []) + (snapshot?.subAccounts.flatMap(\.windows) ?? [])).filter { !$0.isArgonPool }
        // The last window that is used up decides when this account has room again.
        let reset = windows.filter { $0.usedPercent >= threshold }.compactMap(\.resetsAt).filter { $0 > now }.max()
        until[current.id] = (reset ?? now.addingTimeInterval(24 * 3600)).timeIntervalSince1970
        defaults.set(until, forKey: suggestedKey)
        return true
    }

    /// When the app's current account is used up, suggest the next one with room, or switch to it
    /// if the user turned that on. Does nothing when the user picked the current account themselves.
    /// Returns the account switched to, if any.
    @MainActor
    static func ensureHealthyNativeSession(
        accounts: [AuthAccount],
        usageForAccount: (AuthAccount) -> ProviderUsageSnapshot?,
        nativeSession: NativeSessionManager?,
        threshold: Double = AppSettings.shared.antigravityExhaustionThreshold
    ) async -> AuthAccount? {
        guard let nativeSession, accounts.count > 1 else { return nil }

        var current = accounts.first(where: { nativeSession.isCurrent($0) })
        if let chosen = manualChoiceAccountID, chosen != current?.id {
            // A switch from the `viberouter` command lands before this app re-reads
            // the IDE login. Acting on the stale one would undo that switch.
            nativeSession.redetectCurrent(.antigravity, among: accounts)
            current = accounts.first(where: { nativeSession.isCurrent($0) })
        }
        // Signed out, or signed in to an account VibeRouter does not have: not ours to change.
        guard let current else { return nil }
        let snapshot = usageForAccount(current)
        if keepsManualChoice(current: current, snapshot: snapshot, threshold: threshold) { return nil }
        guard isExhausted(snapshot: snapshot, threshold: threshold),
              let next = nextHealthy(accounts: accounts, usageForAccount: usageForAccount, threshold: threshold),
              next.id != current.id,
              // Also limits automatic mode: an app that would not close is not asked again and again.
              shouldSuggest(leaving: current, snapshot: snapshot, threshold: threshold) else { return nil }

        if switchesAutomatically {
            switch await nativeSession.switchTo(next, restartApp: AppSettings.shared.restartAppOnSwitch, automatic: true) {
            case .switched(let message):
                NSLog("[AntigravityFailover] Auto-switched native session: %@", message)
                return next
            case .failure(let message):
                NSLog("[AntigravityFailover] Auto-switch failed: %@", message)
            }
        }
        NotificationCenter.default.post(name: .accountSwitchSuggested, object: nil, userInfo: [
            "account": next,
            "reason": "\(current.baseDisplayName) has almost no Antigravity usage left. \(next.baseDisplayName) still has room.",
        ])
        return nil
    }
}
