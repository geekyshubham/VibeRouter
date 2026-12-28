import SwiftUI

struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case accounts = "Accounts"
        case apps = "Apps"
        case server = "Server"
        case general = "General"
        case alerts = "Alerts"
        case usage = "Usage"
        case copies = "Copies"
        case advanced = "Advanced"
        var id: String { rawValue }

        var icon: String {
            switch self {
            case .accounts: return "person.crop.circle"
            case .apps: return "app.connected.to.app.below.fill"
            case .general: return "gearshape"
            case .alerts: return "bell"
            case .usage: return "chart.bar"
            case .copies: return "macwindow.on.rectangle"
            case .server: return "server.rack"
            case .advanced: return "wrench.and.screwdriver"
            }
        }
    }

    @ObservedObject var serverManager: ServerManager
    @ObservedObject var authManager: AuthManager
    @ObservedObject var usageStore: UsageStore
    @ObservedObject private var actions = AccountActions.shared
    @State private var pane: Pane

    init(serverManager: ServerManager, authManager: AuthManager, usageStore: UsageStore, pane: Pane = .accounts) {
        self.serverManager = serverManager
        self.authManager = authManager
        self.usageStore = usageStore
        _pane = State(initialValue: pane)
    }

    var body: some View {
        VStack(spacing: 0) {
            SegmentedTabBar(tabs: Pane.allCases, selection: $pane, title: { $0.rawValue }, icon: { $0.icon })
                .padding(.horizontal, DS.Space.xl)
                .padding(.vertical, DS.Space.lg)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            switch pane {
            case .accounts: SettingsAccountsPane(serverManager: serverManager, authManager: authManager, usageStore: usageStore)
            case .apps: SettingsForm { ToolSetupSection(onOpenServer: { pane = .server }) }
            case .general: SettingsGeneralPane(authManager: authManager)
            case .alerts: SettingsAlertsPane()
            case .usage: usage
            case .copies: AppInstancesView(authManager: authManager, usageStore: usageStore)
            case .server: SettingsServerPane()
            case .advanced: SettingsAdvancedPane(serverManager: serverManager)
            }
        }
        .frame(minWidth: 760, maxWidth: .infinity, minHeight: 560, maxHeight: .infinity, alignment: .top)
        .background(Palette.background)
        .sheet(item: $actions.form) { AccountFormSheet(form: $0) }
        .onChange(of: actions.form) { form in if form != nil { pane = .accounts } }
        .onAppear {
            authManager.refreshInBackground()
            serverManager.reloadCustomProviders()
        }
        .onReceive(NotificationCenter.default.publisher(for: .authDirectoryChanged)) { _ in
            authManager.refreshInBackground()
        }
        .textSizeRoot()
    }

    private var usage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                AnalyticsDashboardView(usageStore: usageStore)
                Text("Forecast")
                    .font(DS.Font.heading)
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                QuotaPoolsView(groups: VisibleAccounts.groups(authManager, usageStore))
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(DS.Space.xl)
        }
    }
}

// MARK: - Pieces the panes share

/// A setting's name and, when needed, one line about what it does.
struct SettingLabel: View {
    let title: String
    var detail: String? = nil

    init(_ title: String, _ detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(DS.Font.body)
                .foregroundStyle(Palette.text)
            if let detail {
                Text(detail)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A section title that grows with the text size setting.
struct SettingHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(DS.Font.title)
            .foregroundStyle(Palette.text)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}
