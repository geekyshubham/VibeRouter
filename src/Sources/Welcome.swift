import SwiftUI

/// The first run: the accounts this Mac already has, one more if wanted, what to show, done.
/// The proxy, keys and tools are left for Settings; none of them are needed to see limits.
struct WelcomeView: View {
    enum Step: Int, CaseIterable { case accounts, show, alerts }

    @ObservedObject var serverManager: ServerManager
    @ObservedObject var authManager: AuthManager
    let onFinish: () -> Void

    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var actions = AccountActions.shared
    @StateObject private var found = FoundAccounts()
    @State private var step: Step

    init(serverManager: ServerManager, authManager: AuthManager, step: Step = .accounts, onFinish: @escaping () -> Void) {
        self.serverManager = serverManager
        self.authManager = authManager
        self.onFinish = onFinish
        _step = State(initialValue: step)
    }

    private static let offered: [ServiceType] = [.claude, .codex, .gemini, .antigravity, .copilot, .cursor, .grok, .kiro]

    private var connected: [AuthAccount] { ServiceType.allCases.flatMap { authManager.accounts(for: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                BrandMark(size: 40).padding(.bottom, DS.Space.sm)
                Text(title)
                    .font(DS.Font.heading)
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(DS.Font.body)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, DS.Space.xl)
            .padding(.top, DS.Space.xxl)
            .padding(.bottom, DS.Space.xs)
            SettingsForm {
                switch step {
                case .accounts: accounts
                case .show: show
                case .alerts: finish
                }
            }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            footer
        }
        .frame(minWidth: 520, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .background(Palette.background)
        .searches(found, authManager: authManager, serverManager: serverManager)
        .textSizeRoot()
    }

    private var title: String {
        switch step {
        case .accounts: return "Welcome to VibeRouter"
        case .show: return "What do you want to see?"
        case .alerts: return "Last thing"
        }
    }

    private var subtitle: String {
        switch step {
        case .accounts: return "See how much is left of your AI plans, and when each limit resets. Start with the accounts you use."
        case .show: return "You can change all of this later in Settings."
        case .alerts: return "VibeRouter stays in the menu bar. Click its icon to see your limits."
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private var accounts: some View {
        if !connected.isEmpty {
            SettingsGroup {
                ForEach(connected) { account in
                    HStack(spacing: DS.Space.md) {
                        ProviderIcon(type: account.type)
                        SettingLabel(AccountName.text(for: account), account.type.displayName)
                        Spacer(minLength: 0)
                        Label("Added", systemImage: "checkmark")
                            .font(DS.Font.label)
                            .foregroundStyle(MenuBarDesign.success)
                    }
                }
            } header: { SettingHeader("Your accounts") }
        }
        if !found.accounts.isEmpty || actions.notices[AccountActions.importKey] != nil {
            SettingsGroup { FoundAccountsList(found: found) } header: { SettingHeader("Found on this Mac") }
        } else if found.isSearching {
            HStack(spacing: DS.Space.md) {
                ProgressView().controlSize(.small)
                Text("Looking for accounts on this Mac").foregroundStyle(Palette.textSecondary)
            }
        }
        SettingsGroup {
            ForEach(Self.offered.filter { authManager.accounts(for: $0).isEmpty }, id: \.self) { type in
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack(spacing: DS.Space.md) {
                        ProviderIcon(type: type)
                        SettingLabel(type.displayName, AddAccountMenu.hint(for: type))
                        Spacer(minLength: DS.Space.md)
                        connect(type)
                    }
                    if let signIn = actions.signIns[type.rawValue] { SignInProgress(type: type, signIn: signIn) }
                    if let notice = actions.notices[type.rawValue] { InlineNoticeView(notice: notice) }
                }
            }
        } header: { SettingHeader(connected.isEmpty && found.accounts.isEmpty ? "Connect an account" : "Connect another") }
    }

    /// Only the simple ways. Links, JSON and organizations are in Settings.
    @ViewBuilder
    private func connect(_ type: ServiceType) -> some View {
        if type == .kiro {
            MenuButton(title: "Connect", spokenTitle: "Connect \(type.displayName)") {
                Button("Sign in with Google") { actions.signIn(.kiro, command: .kiroGoogleLogin) }
                Button("Sign in with GitHub") { actions.signIn(.kiro, command: .kiroGitHubLogin) }
                Button("Sign in with AWS Builder ID") { actions.signIn(.kiro, command: .kiroLogin) }
            }
            .fixedSize()
            .disabled(actions.isBusy(type.rawValue))
        } else {
            Button("Connect") { actions.addAccount(type) }
                .disabled(actions.isBusy(type.rawValue))
                .accessibilityLabel("Connect \(type.displayName)")
        }
    }

    @ViewBuilder
    private var show: some View {
        SettingsGroup {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Text("In the menu bar").foregroundStyle(Palette.text).accessibilityHidden(true)
                Picker("In the menu bar", selection: $settings.menuBarStyle) {
                    ForEach(MenuBarStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
        }
        SettingsGroup {
            Toggle(isOn: $settings.showCostEstimates) {
                SettingLabel("Show prices", "What the same use would cost through the API.")
            }
            Toggle(isOn: $settings.hideEmails) {
                SettingLabel("Hide email addresses", "Useful when you share your screen.")
            }
        }
    }

    @ViewBuilder
    private var finish: some View {
        SettingsGroup { AlertsToggleRow() }
        SettingsGroup { LaunchAtLoginRow() }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: DS.Space.md) {
            Text("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
            Spacer(minLength: 0)
            if let previous = Step(rawValue: step.rawValue - 1) {
                Button("Back") { step = previous }.buttonStyle(SoftActionButtonStyle())
            }
            if let next = Step(rawValue: step.rawValue + 1) {
                Button(step == .accounts && connected.isEmpty ? "Skip" : "Continue") { step = next }
                    .buttonStyle(ProminentActionButtonStyle())
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Done", action: onFinish)
                    .buttonStyle(ProminentActionButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Space.xl)
    }
}
