import SwiftUI

struct MenuBarPanelView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case forecast = "Forecast"
        case status = "Status"
        case analytics = "Analytics"
        var id: String { rawValue }
    }

    @ObservedObject var serverManager: ServerManager
    @ObservedObject var authManager: AuthManager
    @ObservedObject var usageStore: UsageStore
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var proxy = ProxyController.shared
    @ObservedObject private var network = NetworkStatus.shared
    @ObservedObject private var remote = RemoteServer.shared
    /// The exact overall panel height, provided by the controller (which sets the
    /// popover's `contentSize` to match). The scroll area fills the space left after
    /// the header, tab bar, and footer, so content scrolls inside a fixed window
    /// that always fits on screen.
    var panelHeight: CGFloat = MenuBarDesign.panelMaxHeight
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    @State private var selectedTab: Tab
    @State private var healthChanges = 0

    init(serverManager: ServerManager, authManager: AuthManager, usageStore: UsageStore,
         panelHeight: CGFloat = MenuBarDesign.panelMaxHeight, tab: Tab = .overview,
         onOpenSettings: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.serverManager = serverManager
        self.authManager = authManager
        self.usageStore = usageStore
        self.panelHeight = panelHeight
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        _selectedTab = State(initialValue: tab)
    }

    private var tabs: [Tab] {
        Tab.allCases.filter {
            switch $0 {
            case .overview, .forecast: return true
            case .status: return settings.showStatusTab
            case .analytics: return settings.showAnalyticsTab
            }
        }
    }

    private var tab: Tab { tabs.contains(selectedTab) ? selectedTab : .overview }

    var body: some View {
        // Countdowns and ages move on by themselves, once a minute.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let _ = healthChanges
            let groups = VisibleAccounts.groups(authManager, usageStore, now: context.date)
            VStack(spacing: 0) {
                header(groups, now: context.date)
                SegmentedTabBar(tabs: tabs, selection: Binding(get: { tab }, set: { selectedTab = $0 }), title: { $0.rawValue })
                    .padding(.horizontal, DS.Space.lg)
                    .padding(.bottom, DS.Space.md)
                Rectangle().fill(Palette.hairline).frame(height: 1)
                ScrollView {
                    VStack(spacing: MenuBarDesign.sectionSpacing) {
                        switch tab {
                        case .overview: overview(groups)
                        case .forecast: QuotaPoolsView(groups: groups, compact: true)
                        case .status: StatusIncidentsView(usageStore: usageStore, compact: true)
                        case .analytics: AnalyticsDashboardView(usageStore: usageStore, compact: true)
                        }
                    }
                    .padding(DS.Space.lg)
                    .id(tab)
                }
                .frame(maxHeight: .infinity)
                Rectangle().fill(Palette.hairline).frame(height: 1)
                footer
            }
        }
        .frame(width: MenuBarDesign.panelWidth, height: panelHeight)
        .background(GlassPanelBackground())
        .onReceive(NotificationCenter.default.publisher(for: AccountHealth.changed)) { _ in healthChanges += 1 }
        .onAppear {
            authManager.refreshInBackground()
            NativeSessionManager.shared.refresh(accounts: accounts)
            refresh()
        }
        .textSizeRoot()
    }

    private var accounts: [ServiceType: [AuthAccount]] { authManager.serviceAccounts.mapValues { $0.accounts } }

    private func refresh(_ types: [ServiceType] = ServiceType.allCases) {
        Task { await usageStore.refreshVisibleProviders(from: types, accounts: accounts) }
        Task { await usageStore.refreshStatus() }
    }

    // MARK: - Header

    private func header(_ groups: [(type: ServiceType, rows: [AccountLimits])], now: Date) -> some View {
        HStack(spacing: DS.Space.xs) {
            BrandMark(size: 28 * DS.Font.scale).padding(.trailing, DS.Space.xs)
            VStack(alignment: .leading, spacing: 1) {
                Text("VibeRouter")
                    .font(DS.Font.size(14, .semibold))
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                freshness(groups.flatMap(\.rows), now: now)
            }
            Spacer(minLength: DS.Space.md)
            if usageStore.isRefreshing || usageStore.isRefreshingStatus {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 28 * DS.Font.scale, height: 28 * DS.Font.scale)
                    .accessibilityLabel("Updating")
            } else {
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(IconActionButtonStyle())
                    .help("Update now")
                    .accessibilityLabel("Update now")
            }
            Button(action: onOpenSettings) { Image(systemName: "gearshape") }
                .buttonStyle(IconActionButtonStyle())
                .help("Settings")
                .accessibilityLabel("Settings")
        }
        .padding(.leading, DS.Space.lg)
        .padding(.trailing, DS.Space.md)
        .padding(.top, DS.Space.lg)
        .padding(.bottom, DS.Space.md)
    }

    @ViewBuilder
    private func freshness(_ rows: [AccountLimits], now: Date) -> some View {
        let updated = Freshness.oldest(rows)
        if !network.isOnline {
            Label(updated.map { "Offline. Numbers from \(Freshness.age($0, now: now))" } ?? "This Mac is offline", systemImage: "wifi.slash")
                .font(DS.Font.label)
                .foregroundStyle(MenuBarDesign.warning)
        } else if rows.contains(where: \.isStale) {
            Label("Some numbers are from \(updated.map { Freshness.age($0, now: now) } ?? "earlier")", systemImage: "clock.arrow.circlepath")
                .font(DS.Font.label)
                .foregroundStyle(MenuBarDesign.warning)
        } else if updated != nil {
            Text(Freshness.text(updatedAt: updated, now: now))
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
        } else if usageStore.isRefreshing {
            Text("Reading limits").font(DS.Font.label).foregroundStyle(Palette.textSecondary)
        }
    }

    // MARK: - Overview

    @ViewBuilder
    private func overview(_ groups: [(type: ServiceType, rows: [AccountLimits])]) -> some View {
        SwitchSuggestionCard()
        ProxyFailureCard()
        if groups.isEmpty { emptyState }
        ForEach(groups, id: \.type) { group in
            ProviderUsageCardView(
                serviceType: group.type,
                rows: group.rows,
                isProviderEnabled: serverManager.isProviderEnabled(group.type.providerKey),
                statusLevel: usageStore.statusLevel(for: group.type),
                onChanged: { refresh([group.type]) }
            )
        }
        if usageStore.analytics != nil, settings.showAnalyticsTab { todayLine }
    }

    /// Spending in one line. The rest is in Analytics.
    private var todayLine: some View {
        let tokens = usageStore.analytics?.totalTokensSession ?? 0
        let cost = usageStore.analytics?.totalCostUSDSession ?? 0
        return Button { selectedTab = .analytics } label: {
            HStack(spacing: DS.Space.sm) {
                Text("Today: \(UsageNumberFormatter.tokens(tokens)) tokens"
                     + (settings.showCostEstimates ? ", \(UsageNumberFormatter.usd(cost)) at API prices" : ""))
                    .foregroundStyle(Palette.textSecondary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            }
            .font(DS.Font.label)
            .padding(.horizontal, DS.Space.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Analytics")
    }

    @ViewBuilder
    private var emptyState: some View {
        let hasHidden = accounts.values.contains { !$0.isEmpty }
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(hasHidden ? "Every provider is hidden" : "No accounts yet")
                    .font(DS.Font.title)
                    .foregroundStyle(Palette.text)
                Text(hasHidden ? "Choose which providers to show in Settings."
                     : "Connect one to see how much is left and when it resets.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(hasHidden ? "Open Settings" : "Connect an account", action: onOpenSettings)
                .buttonStyle(ProminentActionButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DS.Space.xl)
        .cardSurface(tint: Palette.accent)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: DS.Space.md) {
            let server = proxy.state.isRunning ? remote.footer : nil
            PulsingDot(color: server == nil ? proxy.state.color : remote.color, active: proxy.state != .stopped, size: 7)
            Text(server ?? proxy.state.title)
                .font(DS.Font.label)
                .foregroundStyle(Palette.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            ProxyToggleButton()
            Menu {
                Button("Open console") { ConsoleOpener.open() }.disabled(!proxy.state.isRunning)
                Button("Copy proxy address") { AccountActions.copy(ProxyActions.address) }
                Divider()
                Button("Quit VibeRouter", action: onQuit)
            } label: {
                Image(systemName: "ellipsis")
                    .font(DS.Font.size(13))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(width: 28 * DS.Font.scale, height: 28 * DS.Font.scale)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, DS.Space.lg)
        .padding(.vertical, DS.Space.md)
    }
}

extension ServiceType {
    /// The name the proxy's configuration uses.
    var providerKey: String {
        switch self {
        case .copilot: return "github-copilot"
        case .grok: return "xai"
        default: return rawValue
        }
    }
}
