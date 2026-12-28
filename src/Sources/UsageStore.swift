import AppKit
import Combine
import Foundation

final class UsageStore: ObservableObject {
    /// Limits of the accounts that exist and are switched on right now. Filtered on read, so a
    /// removed or disabled account stops counting at once instead of after the next sweep.
    var usageByAccountID: [String: ProviderUsageSnapshot] {
        let current = enabledAccountIDs()
        return recordedUsage.filter { current.contains($0.key) }
    }
    @Published private var recordedUsage: [String: ProviderUsageSnapshot] = [:]
    @Published private(set) var costByProvider: [String: ProviderCostSnapshot] = [:]
    @Published private(set) var providerStatuses: [ProviderStatusSnapshot] = []
    @Published private(set) var analytics: AnalyticsOverview?
    /// Day currently shown by the date pickers. Defaults to today.
    @Published private(set) var selectedDay: UsageDayKey = UsageDayKey(date: Date())
    /// Usage for `selectedDay`, read from the persisted day store.
    @Published private(set) var dailySummary: DailyUsageSummary = .empty(day: UsageDayKey(date: Date()))
    /// Days that hold at least one usage row, most recent first.
    @Published private(set) var daysWithUsage: [UsageDayKey] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var isRefreshingStatus = false
    @Published private(set) var lastRefreshAt: Date?
    @Published private(set) var lastStatusRefreshAt: Date?
    /// Account IDs still waiting on a network usage response.
    @Published private(set) var pendingAccountIDs: Set<String> = []

    private var refreshTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var timer: Timer?
    private var statusTimer: Timer?
    private var accountsProvider: () -> [ServiceType: [AuthAccount]] = { [:] }
    private var refreshGeneration: UInt64 = 0
    /// Native IDE switcher — used to auto-failover Antigravity after a quota refresh.
    weak var nativeSession: NativeSessionManager?
    private var observers: [NSObjectProtocol] = []
    private var settingsSubscriptions: Set<AnyCancellable> = []
    /// One full-history rebuild attempt per launch; a failed one is retried next launch.
    private var fullRescanAttempted: Set<String> = []

    typealias FetchUsage = (ServiceType, AuthAccount) async -> ProviderUsageSnapshot
    typealias ScanCosts = (_ historyDays: Int) async -> (costs: [ProviderCostSnapshot], daily: [ProviderDailyScan])
    private let fetchUsage: FetchUsage
    private let scanCosts: ScanCosts?
    private let recordHistory: @MainActor ([ProviderUsageSnapshot]) -> Void

    /// Tests pass all three closures; with a custom `scanCosts` nothing is written to the day store.
    init(
        fetchUsage: @escaping FetchUsage = {
            if let fromServer = await ServerUsage.shared.snapshot($0, $1) { return fromServer }
            return await NativeUsageFetcher.fetchUsage(for: $0, authFile: $1.filePath, authAccountID: $1.id)
        },
        scanCosts: ScanCosts? = nil,
        recordHistory: @escaping @MainActor ([ProviderUsageSnapshot]) -> Void = {
            QuotaHistoryStore.shared.record($0)
            UsageForecast.shared.record($0)
        }
    ) {
        self.recordHistory = recordHistory
        self.fetchUsage = fetchUsage
        self.scanCosts = scanCosts
        // Days are cut in the local timezone.
        observers.append(NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.invalidateCostScanThrottle()
        })
        // Timers do not run while the Mac sleeps, so limits from before it would be shown as current.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refreshAfterWake() }
        AppSettings.shared.$autoUpdatePricing
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.invalidateCostScanThrottle() }
            .store(in: &settingsSubscriptions)
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        wakeObserver.map(NSWorkspace.shared.notificationCenter.removeObserver)
    }

    private var wakeObserver: NSObjectProtocol?

    /// Wi-Fi needs a few seconds after wake; a check before that only fails.
    private func refreshAfterWake() {
        guard timer != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.timer != nil else { return }
            Task { await self.refreshVisibleProviders(from: ServiceType.allCases, accounts: self.accountsProvider()) }
            Task { await self.refreshStatus() }
        }
    }

    private func enabledAccountIDs() -> Set<String> {
        Set(accountsProvider().values.joined().filter { !$0.isDisabled }.map(\.id))
    }

    func configure(accountsProvider: @escaping () -> [ServiceType: [AuthAccount]]) {
        self.accountsProvider = accountsProvider
    }

    /// Last time we ran the expensive local session/cost filesystem scan.
    private var lastCostScanAt: Date?
    private static let costScanMinInterval: TimeInterval = 15 * 60

    /// Drop the cost-scan throttle so the next refresh re-reads local CLI logs.
    func invalidateCostScanThrottle() {
        lastCostScanAt = nil
    }

    func startAutoRefresh(immediate: Bool = true) {
        let interval = AppSettings.shared.usageRefreshInterval
        let statusInterval = AppSettings.shared.statusRefreshInterval
        timer?.invalidate()
        // Interval is user-configurable (default 3 min). 90s was thrashing CPU with full re-fetches.
        let usageTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { await self.refreshVisibleProviders(from: ServiceType.allCases, accounts: self.accountsProvider()) }
        }
        // Tolerance lets macOS coalesce timers → fewer wakeups, lower idle CPU.
        usageTimer.tolerance = interval * 0.2
        timer = usageTimer

        statusTimer?.invalidate()
        let stTimer = Timer.scheduledTimer(withTimeInterval: statusInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { await self.refreshStatus() }
        }
        stTimer.tolerance = statusInterval * 0.2
        statusTimer = stTimer

        guard immediate else { return }
        // Don't block the caller on the first full sweep — results stream in.
        Task { await refreshVisibleProviders(from: ServiceType.allCases, accounts: accountsProvider()) }
        Task { await refreshStatus() }
    }

    /// Re-schedule timers after the user changes refresh cadence (no immediate refresh burst).
    func applyRefreshSettings() {
        startAutoRefresh(immediate: false)
    }

    func stopAutoRefresh() {
        timer?.invalidate()
        timer = nil
        statusTimer?.invalidate()
        statusTimer = nil
        refreshTask?.cancel()
        statusTask?.cancel()
    }

    func refreshStatus() async {
        statusTask?.cancel()
        await MainActor.run { isRefreshingStatus = true }

        let accounts = accountsProvider()
        // Only providers that currently have at least one account.
        let connected = Set(accounts.compactMap { type, list -> ServiceType? in
            list.isEmpty ? nil : type
        })

        var credentials = ProviderStatusService.ProbeCredentials()
        // Collect Grok/xAI OAuth tokens for authenticated health checks (never logged).
        if let grokAccounts = accounts[.grok] {
            var tokens: [String] = []
            for account in grokAccounts where !account.isDisabled {
                if let payload = NativeUsageFetcher.readAuthPayload(at: account.filePath),
                   let token = payload["access_token"] as? String,
                   !token.isEmpty
                {
                    tokens.append(token)
                }
            }
            if !tokens.isEmpty {
                credentials.accessTokensBySourceKey["grok"] = tokens
            }
        }

        statusTask = Task { [weak self] in
            let statuses = await ProviderStatusService.fetch(
                forConnected: connected,
                credentials: credentials
            )
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                self.providerStatuses = statuses
                self.isRefreshingStatus = false
                self.lastStatusRefreshAt = Date()
            }
        }
        await statusTask?.value
    }

    /// Operational status for a given VibeRouter provider (Overview dots).
    func statusLevel(for serviceType: ServiceType) -> ProviderStatusLevel? {
        providerStatuses.first { $0.serviceTypes.contains(serviceType) }?.level
    }

    func statusSnapshot(for serviceType: ServiceType) -> ProviderStatusSnapshot? {
        providerStatuses.first { $0.serviceTypes.contains(serviceType) }
    }

    /// Concurrently fetch usage for every visible account.
    /// Each account is published to the UI as soon as its API response arrives
    /// (fast providers appear first; slow ones keep showing a spinner).
    func refreshVisibleProviders(from serviceTypes: [ServiceType], accounts: [ServiceType: [AuthAccount]] = [:]) async {
        // Avoid overlapping full sweeps (timer + manual refresh + onAppear).
        if isRefreshing {
            return
        }
        refreshTask?.cancel()
        refreshGeneration &+= 1
        let generation = refreshGeneration

        let targets: [(ServiceType, AuthAccount)] = serviceTypes.flatMap { type in
            guard type.usageProviderID != nil else { return [(ServiceType, AuthAccount)]() }
            return (accounts[type] ?? [])
                .filter { account in
                    if account.isDisabled { return false }
                    if !account.isExpired || RemoteServer.shared.hasOnline(account.id) { return true }
                    // Stale cli-proxy copies still have a live native CLI session.
                    if type == .grok,
                       let local = NativeUsageFetcher.readGrokAppPayload(),
                       !NativeUsageFetcher.isGrokCredentialExpired(local)
                    {
                        if let accountEmail = account.email,
                           let localEmail = local["email"] as? String
                        {
                            return accountEmail.caseInsensitiveCompare(localEmail) == .orderedSame
                        }
                        return true
                    }
                    if type == .codex,
                       let local = NativeUsageFetcher.readCodexAppPayload(),
                       let token = local["access_token"] as? String,
                       let exp = CodexWorkspaceCredentials.accessTokenExpiry(token),
                       exp > Date()
                    {
                        if let accountEmail = account.email,
                           let localEmail = local["email"] as? String
                        {
                            return accountEmail.caseInsensitiveCompare(localEmail) == .orderedSame
                        }
                        return true
                    }
                    return false
                }
                .map { (type, $0) }
        }

        let targetIDs = Set(targets.map(\.1.id))
        let enabledIDs = enabledAccountIDs()
        await UsagePoller.shared.forgetAccounts(except: Set(accountsProvider().values.joined().map(\.id)))
        await MainActor.run {
            recordedUsage = recordedUsage.filter { enabledIDs.contains($0.key) || targetIDs.contains($0.key) }
            // An expired login is not checked, so its limits must not look current.
            for account in serviceTypes.flatMap({ accounts[$0] ?? [] }) where account.isExpired && !targetIDs.contains(account.id) {
                guard let existing = recordedUsage[account.id], existing.hasLimits else { continue }
                recordedUsage[account.id] = existing.with(
                    errorMessage: AccountHealth.needsSignInReason(account.id) ?? "This login has expired. Sign in again to update its limits.",
                    isStale: true
                )
            }
        }

        guard !targets.isEmpty else {
            await MainActor.run {
                isRefreshing = false
                pendingAccountIDs = []
                startCostScan()
            }
            return
        }

        let pendingIDs = Set(targets.map(\.1.id))

        await MainActor.run {
            isRefreshing = true
            pendingAccountIDs = pendingIDs
            for (type, account) in targets {
                guard let providerID = type.usageProviderID else { continue }
                // Keep last-known numbers visible while the new request is in flight.
                if let existing = recordedUsage[account.id], existing.hasLimits || existing.errorMessage != nil {
                    recordedUsage[account.id] = existing.with(
                        accountEmail: existing.accountEmail ?? account.email ?? account.login,
                        isRefreshing: true
                    )
                } else {
                    recordedUsage[account.id] = .empty(
                        authAccountID: account.id,
                        providerID: providerID,
                        accountEmail: account.email ?? account.login,
                        refreshing: true
                    )
                }
            }
        }

        refreshTask = Task { [weak self] in
            guard let self else { return }

            // Results stream into the UI one by one.
            await withTaskGroup(of: Void.self) { group in
                for (type, account) in targets {
                    group.addTask {
                        let usage = await self.fetchUsage(type, account)
                        // Drop stale results if a newer refresh was started.
                        guard !Task.isCancelled else { return }
                        await self.publishUsage(usage, generation: generation, accountID: account.id)
                    }
                }

                await group.waitForAll()
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                // Only clear the global spinner for the latest generation.
                guard generation == self.refreshGeneration else { return }
                self.isRefreshing = false
                self.pendingAccountIDs = []
                self.lastRefreshAt = Date()
                self.startCostScan()
            }
            await self.runAntigravityFailover()
        }

        // Waiters still block until the sweep completes, but the UI updates earlier
        // via intermediate MainActor publishes above.
        await refreshTask?.value
    }

    // MARK: - Cost scan

    private var costScanTask: Task<Void, Never>?

    /// Reads the local logs apart from the limits sweep. It used to live inside the sweep, where
    /// the next refresh cancelled any scan slower than the refresh interval and threw its result
    /// away. One runs at a time and always finishes.
    @MainActor
    func startCostScan() {
        guard costScanTask == nil else { return }
        let last = lastCostScanAt
        costScanTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let due = last.map { Date().timeIntervalSince($0) >= Self.costScanMinInterval } ?? true
            // A turn written since the last scan shows on the next refresh, not minutes later.
            if due || LocalTokenCostScanner.hasActivity(since: last ?? .distantPast) {
                await self.scanLocalCosts()
            }
            await MainActor.run { self.costScanTask = nil }
        }
    }

    /// For callers that must see the result, such as tests.
    func waitForCostScan() async {
        await costScanTask?.value
    }

    private func scanLocalCosts() async {
        let startedAt = Date()
        let historyDays = await MainActor.run { AppSettings.shared.analyticsHistoryDays }
        let result: (costs: [ProviderCostSnapshot], daily: [ProviderDailyScan])
        if let scanCosts {
            result = await scanCosts(historyDays)
        } else {
            // Keep list prices current (daily; no-op when fresh or switched off) before pricing the scan.
            await RemotePricingCatalog.refreshIfStale()
            result = LocalTokenCostScanner.sweep(historyDays: historyDays)
            UsageDailyStore.record(scans: result.daily)
        }
        await MainActor.run {
            // A provider the user no longer has logs for must not keep its old totals.
            self.costByProvider = Dictionary(result.costs.map { ($0.providerID, $0) }, uniquingKeysWith: { first, _ in first })
            self.analytics = AnalyticsEngine.overview(from: result.costs, historyDays: historyDays)
            self.lastCostScanAt = startedAt
            self.refreshDailySummary()
        }
        guard scanCosts == nil else { return }

        let pending = await MainActor.run { () -> Set<String> in
            let pending = UsageDailyStore.pendingFullRescanProviders().subtracting(self.fullRescanAttempted)
            self.fullRescanAttempted.formUnion(pending)
            return pending
        }
        guard !pending.isEmpty else { return }
        UsageDailyStore.recordFullRescan(LocalTokenCostScanner.fullHistoryDailyScans(providers: pending))
        await MainActor.run { self.refreshDailySummary() }
    }

    var allSnapshots: [ProviderUsageSnapshot] { Array(usageByAccountID.values) }

    func snapshot(for account: AuthAccount) -> ProviderUsageSnapshot? {
        account.isDisabled ? nil : recordedUsage[account.id]
    }

    /// Cockpit-style: after each quota sweep, if the native Antigravity session
    /// is on an exhausted account, switch it to the next healthy one.
    @MainActor
    private func runAntigravityFailover() async {
        let accounts = accountsProvider()[.antigravity] ?? []
        guard accounts.count > 1 else { return }
        _ = await AntigravityAutoRouter.ensureHealthyNativeSession(
            accounts: accounts,
            usageForAccount: { snapshot(for: $0) },
            nativeSession: nativeSession
        )
    }

    func cost(for serviceType: ServiceType) -> ProviderCostSnapshot? {
        guard let id = serviceType.usageProviderID else { return nil }
        return costByProvider[id]
    }

    // MARK: - Usage by date

    /// Whether the pickers should track the current calendar day. True until the user
    /// explicitly selects a past date; restored when they pick today again. Without this,
    /// an app left running kept showing yesterday's card after midnight as if it were today.
    private var selectionFollowsToday = true

    /// Point both date pickers at a different day and republish its summary.
    @MainActor
    func selectDay(_ day: UsageDayKey) {
        selectedDay = day
        selectionFollowsToday = (day == UsageDayKey(date: Date()))
        refreshDailySummary()
    }

    @MainActor
    func selectDay(date: Date) {
        selectDay(UsageDayKey(date: date))
    }

    /// Re-read the selected day from the persisted store. Cheap (locked dictionary
    /// lookup) — the expensive scan already happened.
    @MainActor
    func refreshDailySummary() {
        if selectionFollowsToday {
            let today = UsageDayKey(date: Date())
            if selectedDay != today { selectedDay = today }
        }
        dailySummary = UsageDailyStore.summary(for: selectedDay)
        daysWithUsage = UsageDailyStore.availableDays()
    }

    /// Oldest day with recorded usage, for clamping the picker's range. Nil when the
    /// store is still empty, in which case callers should fall back to today.
    var earliestDayWithUsage: UsageDayKey? {
        daysWithUsage.last
    }

    /// Clears the in-memory live snapshots. Deliberately does NOT touch the persisted
    /// day history — that is accumulated data the user expects to survive a refresh,
    /// not a cache of the current session.
    func clearCachedUsage() {
        recordedUsage = [:]
        costByProvider = [:]
        analytics = nil
        lastRefreshAt = nil
        pendingAccountIDs = []
        isRefreshing = false
    }

    /// Worst status level among tracked providers (for menu header badge).
    var overallStatusLevel: ProviderStatusLevel {
        providerStatuses.map(\.level).min(by: { $0.sortRank < $1.sortRank }) ?? .unknown
    }

    var activeIncidentCount: Int {
        providerStatuses.reduce(0) { $0 + $1.incidents.count }
    }

    // MARK: - Streaming publishes

    @MainActor
    private func publishUsage(_ usage: ProviderUsageSnapshot, generation: UInt64, accountID: String) {
        guard generation == refreshGeneration else { return }
        // The account may have been removed or switched off while its check was running.
        if enabledAccountIDs().contains(accountID) { recordedUsage[accountID] = sanitize(usage) }
        pendingAccountIDs.remove(accountID)
        // Global spinner stays until every account finishes (or a new refresh starts).
        if pendingAccountIDs.isEmpty {
            isRefreshing = false
            lastRefreshAt = Date()
            recordHistory(allSnapshots)
        }
    }

    private func sanitize(_ snapshot: ProviderUsageSnapshot) -> ProviderUsageSnapshot {
        guard let message = snapshot.errorMessage?.lowercased(),
              (message.contains("install") && message.contains("usage"))
                || message.contains("cli not found")
                || message.contains("command not found")
        else { return snapshot.with() }
        return snapshot.with(errorMessage: "Usage limits unavailable — refresh or re-authenticate in Settings")
    }
}
