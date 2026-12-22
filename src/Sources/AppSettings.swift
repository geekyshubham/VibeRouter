import Foundation
import Combine
import AppKit

/// User-facing preferences for VibeRouter, persisted in `UserDefaults`.
/// Kept intentionally small and observable so views update live and services
/// (auto-refresh, wake scheduler, account switching) can read a single source of truth.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults: UserDefaults
    private var isLoading = false

    // MARK: Refresh cadence

    /// How often usage/quota is refreshed, in minutes (1…30).
    @Published var usageRefreshMinutes: Double {
        didSet { persist(usageRefreshMinutes.clamped(to: 1...30), forKey: Keys.usageRefreshMinutes) }
    }

    /// How often provider status pages are polled, in minutes (2…60).
    @Published var statusRefreshMinutes: Double {
        didSet { persist(statusRefreshMinutes.clamped(to: 2...60), forKey: Keys.statusRefreshMinutes) }
    }

    /// History window for local analytics scans, in days.
    @Published var analyticsHistoryDays: Int {
        didSet { persist(analyticsHistoryDays, forKey: Keys.analyticsHistoryDays) }
    }

    // MARK: Analytics / UI customization

    @Published var showCostEstimates: Bool {
        didSet { persist(showCostEstimates, forKey: Keys.showCostEstimates) }
    }

    /// "system", "light" or "dark". Applied app-wide through `NSApp.appearance`.
    @Published var appearanceMode: String {
        didSet {
            persist(appearanceMode, forKey: Keys.appearanceMode)
            applyAppearance()
        }
    }

    /// Nil follows the system setting.
    func applyAppearance() {
        let name: NSAppearance.Name? = switch appearanceMode {
        case "light": .aqua
        case "dark": .darkAqua
        default: nil
        }
        let appearance = name.flatMap(NSAppearance.init(named:))
        NSApp?.appearance = appearance
        // Popovers and existing windows inherit from the menu bar or cache their
        // appearance, so push the choice to every open window as well.
        NSApp?.windows.forEach { $0.appearance = appearance }
        NotificationCenter.default.post(name: .appearanceModeChanged, object: appearance)
    }

    @Published var showStatusTab: Bool {
        didSet { persist(showStatusTab, forKey: Keys.showStatusTab) }
    }

    @Published var showAnalyticsTab: Bool {
        didSet { persist(showAnalyticsTab, forKey: Keys.showAnalyticsTab) }
    }

    /// Auto-update model list-prices from the remote pricing feed (models.dev) so cost
    /// estimates track real prices. When off, the built-in static catalog is used.
    @Published var autoUpdatePricing: Bool {
        didSet { persist(autoUpdatePricing, forKey: Keys.autoUpdatePricing) }
    }

    /// What the menu bar shows next to the icon.
    @Published var menuBarStyle: MenuBarStyle {
        didSet { persist(menuBarStyle.rawValue, forKey: Keys.menuBarStyle) }
    }

    /// The account the menu bar follows. Empty means whichever account is closest to its limit.
    @Published var menuBarAccountID: String {
        didSet { persist(menuBarAccountID, forKey: Keys.menuBarAccountID) }
    }

    /// The on/off form the `viberouter` command uses.
    var menuBarUsageBadge: Bool {
        get { menuBarStyle != .icon }
        set { if newValue != menuBarUsageBadge { menuBarStyle = newValue ? .percent : .icon } }
    }

    /// 1, 1.15 or 1.3. Applied to every window through `DS.Font`.
    @Published var textScale: Double {
        didSet { persist(textScale, forKey: Keys.textScale) }
    }

    // MARK: Names, order and privacy

    /// Names the user gave to accounts, by `AuthAccount.id`.
    @Published var accountNicknames: [String: String] {
        didSet { persist(accountNicknames, forKey: Keys.accountNicknames) }
    }

    /// Shortens email addresses everywhere, for screen sharing.
    @Published var hideEmails: Bool {
        didSet { persist(hideEmails, forKey: Keys.hideEmails) }
    }

    /// Providers in the order the user chose. Empty sorts by how close each is to its limit.
    @Published var providerOrder: [String] {
        didSet { persist(providerOrder, forKey: Keys.providerOrder) }
    }

    /// Providers left out of the panel, the menu bar and alerts.
    @Published var hiddenProviders: Set<String> {
        didSet { persist(Array(hiddenProviders).sorted(), forKey: Keys.hiddenProviders) }
    }

    // MARK: Alerts

    @Published var alertsEnabled: Bool {
        didSet { persist(alertsEnabled, forKey: Keys.alertsEnabled) }
    }

    /// False until the user, or an upgrade that already had permission, decided about alerts.
    var hasChosenAlerts: Bool { defaults.object(forKey: Keys.alertsEnabled) != nil }

    @Published var alertNearlyOut: Bool {
        didSet { persist(alertNearlyOut, forKey: Keys.alertNearlyOut) }
    }

    /// Percent used at which the first and the second warning are sent.
    @Published var alertFirstPercent: Int {
        didSet { persist(alertFirstPercent, forKey: Keys.alertFirstPercent) }
    }

    @Published var alertSecondPercent: Int {
        didSet { persist(alertSecondPercent, forKey: Keys.alertSecondPercent) }
    }

    @Published var alertLimitReset: Bool {
        didSet { persist(alertLimitReset, forKey: Keys.alertLimitReset) }
    }

    @Published var alertNeedsSignIn: Bool {
        didSet { persist(alertNeedsSignIn, forKey: Keys.alertNeedsSignIn) }
    }

    /// The first-run welcome has been finished or skipped.
    var welcomeFinished: Bool {
        get { defaults.bool(forKey: Keys.welcomeFinished) }
        set { defaults.set(newValue, forKey: Keys.welcomeFinished) }
    }

    // MARK: Account switching

    /// Quit + relaunch the associated desktop app after switching accounts.
    @Published var restartAppOnSwitch: Bool {
        didSet { persist(restartAppOnSwitch, forKey: Keys.restartAppOnSwitch) }
    }

    /// Ask for confirmation before switching the active native session.
    @Published var confirmBeforeSwitch: Bool {
        didSet { persist(confirmBeforeSwitch, forKey: Keys.confirmBeforeSwitch) }
    }

    // MARK: Wake scheduler

    /// Master switch for the automatic "wake 5h window" scheduler.
    @Published var autoWakeEnabled: Bool {
        didSet { persist(autoWakeEnabled, forKey: Keys.autoWakeEnabled) }
    }

    /// Provider IDs the scheduler is allowed to wake automatically.
    @Published var autoWakeProviderIDs: Set<String> {
        didSet { persist(Array(autoWakeProviderIDs), forKey: Keys.autoWakeProviderIDs) }
    }

    /// Minutes to wait after a quota window resets before firing the keep-alive.
    @Published var autoWakeGraceMinutes: Double {
        didSet { persist(autoWakeGraceMinutes.clamped(to: 0...60), forKey: Keys.autoWakeGraceMinutes) }
    }

    // MARK: - Antigravity auto-failover

    /// Suggest another Antigravity account when the current one reaches the threshold.
    /// It never switches by itself: see `.accountSwitchSuggested`.
    @Published var antigravityAutoSwitchEnabled: Bool {
        didSet { persist(antigravityAutoSwitchEnabled, forKey: Keys.antigravityAutoSwitchEnabled) }
    }

    /// Peak used% at or above which an Antigravity account counts as exhausted.
    @Published var antigravityExhaustionThreshold: Double {
        didSet { persist(antigravityExhaustionThreshold.clamped(to: 50...100), forKey: Keys.antigravityExhaustionThreshold) }
    }

    // MARK: Derived

    /// "Last 30 days", from the history setting. Every total over that range uses this.
    var historyLabel: String { analyticsHistoryDays == 1 ? "Today" : "Last \(analyticsHistoryDays) days" }

    var usageRefreshInterval: TimeInterval { usageRefreshMinutes.clamped(to: 1...30) * 60 }
    var statusRefreshInterval: TimeInterval { statusRefreshMinutes.clamped(to: 2...60) * 60 }

    /// Providers that can be auto-woken (same set QuotaWakeService supports).
    static let wakeableProviderIDs: [String] = ["codex", "claude", "antigravity", "gemini"]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isLoading = true

        usageRefreshMinutes = defaults.number(forKey: Keys.usageRefreshMinutes, default: 3)
        statusRefreshMinutes = defaults.number(forKey: Keys.statusRefreshMinutes, default: 10)
        analyticsHistoryDays = defaults.integer(forKey: Keys.analyticsHistoryDays, default: 30)
        showCostEstimates = defaults.bool(forKey: Keys.showCostEstimates, default: true)
        appearanceMode = defaults.string(forKey: Keys.appearanceMode) ?? "system"
        showStatusTab = defaults.bool(forKey: Keys.showStatusTab, default: true)
        showAnalyticsTab = defaults.bool(forKey: Keys.showAnalyticsTab, default: true)
        autoUpdatePricing = defaults.bool(forKey: Keys.autoUpdatePricing, default: true)
        // The old on/off badge becomes "percentage".
        menuBarStyle = defaults.string(forKey: Keys.menuBarStyle).flatMap(MenuBarStyle.init)
            ?? (defaults.bool(forKey: Keys.menuBarUsageBadge) ? .percent : .icon)
        menuBarAccountID = defaults.string(forKey: Keys.menuBarAccountID) ?? ""
        textScale = defaults.number(forKey: Keys.textScale, default: 1).clamped(to: 1...1.3)
        accountNicknames = defaults.dictionary(forKey: Keys.accountNicknames) as? [String: String] ?? [:]
        hideEmails = defaults.bool(forKey: Keys.hideEmails)
        providerOrder = defaults.stringArray(forKey: Keys.providerOrder) ?? []
        hiddenProviders = Set(defaults.stringArray(forKey: Keys.hiddenProviders) ?? [])
        alertsEnabled = defaults.bool(forKey: Keys.alertsEnabled)
        alertNearlyOut = defaults.bool(forKey: Keys.alertNearlyOut, default: true)
        alertFirstPercent = defaults.integer(forKey: Keys.alertFirstPercent, default: 80)
        alertSecondPercent = defaults.integer(forKey: Keys.alertSecondPercent, default: 95)
        alertLimitReset = defaults.bool(forKey: Keys.alertLimitReset, default: true)
        alertNeedsSignIn = defaults.bool(forKey: Keys.alertNeedsSignIn, default: true)
        restartAppOnSwitch = defaults.bool(forKey: Keys.restartAppOnSwitch, default: true)
        confirmBeforeSwitch = defaults.bool(forKey: Keys.confirmBeforeSwitch, default: true)
        autoWakeEnabled = defaults.bool(forKey: Keys.autoWakeEnabled, default: false)
        autoWakeGraceMinutes = defaults.number(forKey: Keys.autoWakeGraceMinutes, default: 3)
        antigravityAutoSwitchEnabled = defaults.bool(forKey: Keys.antigravityAutoSwitchEnabled, default: false)
        antigravityExhaustionThreshold = defaults.number(forKey: Keys.antigravityExhaustionThreshold, default: 95)

        if let stored = defaults.array(forKey: Keys.autoWakeProviderIDs) as? [String] {
            autoWakeProviderIDs = Set(stored)
        } else {
            autoWakeProviderIDs = ["codex"]
        }

        isLoading = false
    }

    private func persist(_ value: Any, forKey key: String) {
        guard !isLoading else { return }
        defaults.set(value, forKey: key)
    }

    private enum Keys {
        static let usageRefreshMinutes = "ultra.usageRefreshMinutes"
        static let statusRefreshMinutes = "ultra.statusRefreshMinutes"
        static let analyticsHistoryDays = "ultra.analyticsHistoryDays"
        static let showCostEstimates = "ultra.showCostEstimates"
        static let appearanceMode = "ultra.appearanceMode"
        static let showStatusTab = "ultra.showStatusTab"
        static let showAnalyticsTab = "ultra.showAnalyticsTab"
        static let autoUpdatePricing = "ultra.autoUpdatePricing"
        static let menuBarUsageBadge = "ultra.menuBarUsageBadge"
        static let menuBarStyle = "ultra.menuBarStyle"
        static let menuBarAccountID = "ultra.menuBarAccountID"
        static let textScale = "ultra.textScale"
        static let accountNicknames = "ultra.accountNicknames"
        static let hideEmails = "ultra.hideEmails"
        static let providerOrder = "ultra.providerOrder"
        static let hiddenProviders = "ultra.hiddenProviders"
        static let alertsEnabled = "ultra.alertsEnabled"
        static let alertNearlyOut = "ultra.alertNearlyOut"
        static let alertFirstPercent = "ultra.alertFirstPercent"
        static let alertSecondPercent = "ultra.alertSecondPercent"
        static let alertLimitReset = "ultra.alertLimitReset"
        static let alertNeedsSignIn = "ultra.alertNeedsSignIn"
        static let welcomeFinished = "ultra.welcomeFinished"
        static let restartAppOnSwitch = "ultra.restartAppOnSwitch"
        static let confirmBeforeSwitch = "ultra.confirmBeforeSwitch"
        static let autoWakeEnabled = "ultra.autoWakeEnabled"
        static let autoWakeProviderIDs = "ultra.autoWakeProviderIDs"
        static let autoWakeGraceMinutes = "ultra.autoWakeGraceMinutes"
        static let antigravityAutoSwitchEnabled = "ultra.antigravityAutoSwitchEnabled"
        static let antigravityExhaustionThreshold = "ultra.antigravityExhaustionThreshold"
    }
}

private extension UserDefaults {
    func bool(forKey key: String, default fallback: Bool) -> Bool {
        object(forKey: key) == nil ? fallback : bool(forKey: key)
    }

    func integer(forKey key: String, default fallback: Int) -> Int {
        object(forKey: key) == nil ? fallback : integer(forKey: key)
    }

    func number(forKey key: String, default fallback: Double) -> Double {
        object(forKey: key) == nil ? fallback : double(forKey: key)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
