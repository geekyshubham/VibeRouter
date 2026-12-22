import SwiftUI

/// Accounts first: what this Mac already has, what is connected, and what can be added.
struct SettingsAccountsPane: View {
    @ObservedObject var serverManager: ServerManager
    @ObservedObject var authManager: AuthManager
    @ObservedObject var usageStore: UsageStore
    @StateObject private var found = FoundAccounts()
    @State private var showsMore = false
    @State private var healthChanges = 0

    /// Providers most people have, in the order they are offered.
    private static let common: [ServiceType] = [.claude, .codex, .gemini, .antigravity, .copilot, .cursor, .grok, .kiro, .zai]
    /// These need a file or a key from elsewhere, or report no limits.
    private static let rare: [ServiceType] = [.kimi, .qwen, .codebuddy, .gitlab, .kilo]

    /// API-key providers have rows of their own, made from the configuration.
    private func isCustom(_ type: ServiceType) -> Bool { type == .opencodeGo || type == .experientialLabs }

    private var connected: [ServiceType] {
        let order = Self.common + Self.rare
        return ServiceType.allCases.filter { !isCustom($0) && !authManager.accounts(for: $0).isEmpty }
            .sorted { (order.firstIndex(of: $0) ?? .max) < (order.firstIndex(of: $1) ?? .max) }
    }

    private func hasKeys(_ provider: CustomProviderDefinition) -> Bool {
        provider.inlineKeyCount > 0 || !(serverManager.customProviderCredentials[provider.id] ?? []).isEmpty
    }

    var body: some View {
        let _ = healthChanges
        let connected = connected
        let keyProviders = serverManager.customProviders
        SettingsForm {
            if !found.accounts.isEmpty || AccountActions.shared.notices[AccountActions.importKey] != nil {
                SettingsGroup { FoundAccountsList(found: found) } header: { SettingHeader("Found on this Mac") }
            }
            if !connected.isEmpty || keyProviders.contains(where: hasKeys) {
                SettingsGroup {
                    ForEach(connected, id: \.self) { row($0) }
                    ForEach(keyProviders.filter(hasKeys)) { KeyProviderRow(provider: $0, serverManager: serverManager) }
                } header: { SettingHeader("Connected") }
            }
            SettingsGroup {
                ForEach(Self.common.filter { !connected.contains($0) }, id: \.self) { row($0) }
                Button { showsMore.toggle() } label: {
                    HStack {
                        SettingLabel("More providers", "These need a key, or a sign-in copied from another tool.")
                        Spacer(minLength: DS.Space.md)
                        Image(systemName: showsMore ? "chevron.up" : "chevron.down")
                            .font(DS.Font.size(12, .medium))
                            .foregroundStyle(Palette.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsMore ? "Open" : "Closed")
                if showsMore {
                    ForEach(Self.rare.filter { !connected.contains($0) }, id: \.self) { row($0) }
                    ForEach(keyProviders.filter { !hasKeys($0) }) { KeyProviderRow(provider: $0, serverManager: serverManager) }
                }
            } header: { SettingHeader(connected.isEmpty ? "Connect an account" : "Connect another") }
        }
        .searches(found, authManager: authManager, serverManager: serverManager)
        .onReceive(NotificationCenter.default.publisher(for: AccountHealth.changed)) { _ in healthChanges += 1 }
    }

    private func row(_ type: ServiceType) -> some View {
        ProviderAccountsRow(type: type, accounts: authManager.accounts(for: type), serverManager: serverManager, usageStore: usageStore)
    }
}

/// One provider in Settings: on or off, its accounts, and how to add one.
struct ProviderAccountsRow: View {
    let type: ServiceType
    let accounts: [AuthAccount]
    @ObservedObject var serverManager: ServerManager
    @ObservedObject var usageStore: UsageStore
    @ObservedObject private var actions = AccountActions.shared

    private var isOn: Bool { serverManager.isProviderEnabled(type.providerKey) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack(spacing: DS.Space.md) {
                ProviderIcon(type: type, size: 20, isOn: isOn)
                SettingLabel(type.displayName, accounts.isEmpty ? AddAccountMenu.hint(for: type) : nil)
                Spacer(minLength: DS.Space.md)
                AddAccountMenu(type: type)
                if !accounts.isEmpty {
                    Toggle("Use \(type.displayName)", isOn: Binding(
                        get: { isOn }, set: { serverManager.setProviderEnabled(type.providerKey, enabled: $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .tint(Palette.accentFill)
                    .disabled(serverManager.isProviderToggleLocked(type.providerKey))
                    .help(isOn ? "Tools can use \(type.displayName) through VibeRouter" : "Tools cannot use \(type.displayName) through VibeRouter")
                }
            }
            if !accounts.isEmpty, let reason = serverManager.providerConfigLockReason(type.providerKey) {
                Text(reason)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(accounts) { account in
                AccountSettingsRow(account: account, usage: usageStore.snapshot(for: account), isLastOn: !account.isDisabled && accounts.filter { !$0.isDisabled }.count == 1)
            }
            if let signIn = actions.signIns[type.rawValue] { SignInProgress(type: type, signIn: signIn) }
            if let notice = actions.notices[type.rawValue] {
                InlineNoticeView(notice: notice) { actions.notices[type.rawValue] = nil }
            }
        }
    }
}

/// Everything about adding an account in one button: click for the usual way, hold or press the arrow for the others.
struct AddAccountMenu: View {
    let type: ServiceType
    @ObservedObject private var actions = AccountActions.shared

    var body: some View {
        Group {
            if type == .kiro {
                MenuButton(title: "Add account", spokenTitle: spoken) { kiroItems }
            } else if hasOtherWays {
                MenuButton(title: "Add account", spokenTitle: spoken, action: { actions.addAccount(type) }) { otherWays }
            } else {
                Button("Add account") { actions.addAccount(type) }.accessibilityLabel(spoken)
            }
        }
        .fixedSize()
        .disabled(actions.isBusy(type.rawValue))
    }

    private var spoken: String { "Add a \(type.displayName) account" }

    private var command: AuthCommand? {
        if case .authCommand(let command) = type.connectionAction { return command }
        return nil
    }

    private var signsIn: Bool { command.map { $0.opensBrowser || $0.importsFromDesktopApp } ?? false }
    private var hasOtherWays: Bool { signsIn || type == .zai }

    @ViewBuilder
    private var otherWays: some View {
        if command?.supportsCopyLink == true {
            Button("Copy sign-in link") { actions.addAccount(type, copyLink: true) }
        }
        Button("Paste JSON…") { actions.show(.pasteTokens(type)) }
    }

    /// Kiro has four ways in, and only the one the plan was bought with reaches it.
    @ViewBuilder
    private var kiroItems: some View {
        Button("Sign in with Google") { actions.signIn(.kiro, command: .kiroGoogleLogin) }
        Button("Sign in with GitHub") { actions.signIn(.kiro, command: .kiroGitHubLogin) }
        Button("Sign in with AWS Builder ID") { actions.signIn(.kiro, command: .kiroLogin) }
        Button("Sign in with your organization…") { actions.show(.kiroOrganization(copyLink: false)) }
        Divider()
        Menu("Copy sign-in link") {
            Button("Google") { actions.signIn(.kiro, command: .kiroGoogleLogin, copyLink: true) }
            Button("GitHub") { actions.signIn(.kiro, command: .kiroGitHubLogin, copyLink: true) }
            Button("AWS Builder ID") { actions.signIn(.kiro, command: .kiroLogin, copyLink: true) }
            Button("Organization…") { actions.show(.kiroOrganization(copyLink: true)) }
        }
        Button("Paste JSON…") { actions.show(.pasteTokens(.kiro)) }
    }

    /// What to know before pressing the button. Nil where the browser explains itself.
    static func hint(for type: ServiceType) -> String? {
        switch type {
        case .gemini: return "Uses the default project of your Google account. Change it in Google AI Studio first if you have several."
        case .kiro: return "Sign in the way you bought your plan."
        case .copilot: return "Uses the sign-in of the Copilot app or command on this Mac."
        case .cursor: return "Uses the sign-in of the Cursor app on this Mac."
        case .zai: return "Needs an API key from z.ai."
        case .qwen, .codebuddy, .gitlab, .kilo: return "Needs the sign-in file of its own tool."
        default: return nil
        }
    }
}

/// One account in Settings.
struct AccountSettingsRow: View {
    let account: AuthAccount
    let usage: ProviderUsageSnapshot?
    /// Turning off the last account would leave the provider on with nothing behind it.
    let isLastOn: Bool
    @ObservedObject private var actions = AccountActions.shared
    @ObservedObject private var settings = AppSettings.shared
    @State private var isRenaming = false
    @State private var nickname = ""
    @State private var asksToRemove = false
    @FocusState private var nameHasFocus: Bool

    private var condition: AccountCondition {
        AccountCondition.of(account, usage: usage, signInReason: AccountHealth.needsSignInReason(account.id))
    }

    private var signInReason: String? { if case .needsSignIn(let reason) = condition { return reason }; return nil }
    private var failure: String? { if case .failed(let message) = condition { return message }; return nil }
    private var name: String { AccountName.text(for: account) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(spacing: DS.Space.md) {
                mark.frame(width: 20)
                if isRenaming {
                    TextField("Name", text: $nickname, prompt: Text(Privacy.text(account.baseDisplayName)))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .focused($nameHasFocus)
                        .onSubmit(saveName)
                        .onExitCommand { isRenaming = false }
                    Button("Save", action: saveName)
                    Button("Cancel") { isRenaming = false }
                } else {
                    Text(name)
                        .font(DS.Font.body)
                        .foregroundStyle(account.isDisabled ? Palette.textMuted : Palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Privacy.text(account.baseDisplayName))
                    if let detail {
                        Text(detail)
                            .font(DS.Font.label)
                            .foregroundStyle(Palette.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: DS.Space.md)
                    if actions.busy.contains(account.id) {
                        ProgressView().controlSize(.small).accessibilityLabel("Renewing")
                    }
                    menu
                }
            }
            if let signInReason {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.md) {
                    Text(signInReason)
                        .font(DS.Font.label)
                        .foregroundStyle(MenuBarDesign.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if actions.signIns[account.type.rawValue] == nil {
                        Button("Sign in again") { actions.signInAgain(account) }
                            .accessibilityLabel("Sign in to \(name) again")
                    }
                }
                .padding(.leading, 28)
            }
            if let failure {
                Text(failure)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 28)
            }
            if let notice = actions.notices[account.id] {
                InlineNoticeView(notice: notice) { actions.notices[account.id] = nil }.padding(.leading, 28)
            }
        }
        .alert("Remove \(name)?", isPresented: $asksToRemove) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { actions.remove(account) }
        } message: {
            Text(["VibeRouter forgets this \(account.type.displayName) sign-in. The account itself is not changed.",
                  asksToRemove ? AuthAccountLifecycle.stillSignedInNote(for: account) : nil].compactMap { $0 }.joined(separator: " "))
        }
    }

    @ViewBuilder
    private var mark: some View {
        if signInReason != nil || failure != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(DS.Font.label)
                .foregroundStyle(MenuBarDesign.warning)
                .accessibilityLabel(condition.spokenStatus)
        } else {
            Circle()
                .fill(account.isDisabled ? Palette.textMuted : MenuBarDesign.success)
                .frame(width: 7, height: 7)
                .accessibilityElement()
                .accessibilityLabel(account.isDisabled ? "Turned off" : "Signed in")
        }
    }

    private var detail: String? {
        let parts = [account.isDisabled ? "Off" : nil, account.planLabel].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var menu: some View {
        Menu {
            Button("Rename…") {
                nickname = settings.accountNicknames[account.id] ?? ""
                isRenaming = true
                nameHasFocus = true
            }
            if TokenRefreshService.canRefresh(file: account.filePath) {
                Button("Renew sign-in now") { actions.renew(account) }.disabled(actions.busy.contains(account.id))
            }
            Button(account.isDisabled ? "Turn on" : "Turn off") { actions.setDisabled(account) }
                .disabled(isLastOn)
            Divider()
            Button("Remove…", role: .destructive) { asksToRemove = true }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Actions for \(name)")
    }

    private func saveName() {
        AccountName.setNickname(nickname, for: account)
        isRenaming = false
    }
}

/// A provider that is used with an API key instead of a sign-in.
struct KeyProviderRow: View {
    let provider: CustomProviderDefinition
    @ObservedObject var serverManager: ServerManager
    @ObservedObject private var actions = AccountActions.shared
    @State private var keyToRemove: CustomProviderCredential?

    private var keys: [CustomProviderCredential] { serverManager.customProviderCredentials[provider.id] ?? [] }
    private var isOn: Bool { serverManager.isProviderEnabled(provider.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack(spacing: DS.Space.md) {
                Image(systemName: provider.effectiveIconSystemName)
                    .font(DS.Font.size(14))
                    .foregroundStyle(isOn ? Palette.textSecondary : Palette.textMuted)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                SettingLabel(provider.title, provider.inlineKeyCount > 0 ? "\(provider.inlineKeyCount) key\(provider.inlineKeyCount == 1 ? "" : "s") from your config file" : nil)
                Spacer(minLength: DS.Space.md)
                Button("Add key…") { actions.show(.customKey(provider)) }
                    .disabled(actions.isBusy(provider.id))
                    .accessibilityLabel("Add a \(provider.title) key")
                if provider.inlineKeyCount > 0 || !keys.isEmpty {
                    Toggle("Use \(provider.title)", isOn: Binding(
                        get: { isOn }, set: { serverManager.setProviderEnabled(provider.id, enabled: $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .tint(Palette.accentFill)
                }
            }
            .help(provider.effectiveHelpText)
            ForEach(keys) { key in
                HStack(spacing: DS.Space.md) {
                    Circle()
                        .fill(key.isDisabled ? Palette.textMuted : MenuBarDesign.success)
                        .frame(width: 7, height: 7)
                        .frame(width: 20)
                        .accessibilityLabel(key.isDisabled ? "Turned off" : "On")
                    Text(key.label)
                        .font(DS.Font.body)
                        .foregroundStyle(key.isDisabled ? Palette.textMuted : Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: DS.Space.md)
                    Menu {
                        Button(key.isDisabled ? "Turn on" : "Turn off") { actions.setDisabled(key, of: provider) }
                            .disabled(!key.isDisabled && keys.filter { !$0.isDisabled }.count + provider.inlineKeyCount <= 1)
                        Divider()
                        Button("Remove…", role: .destructive) { keyToRemove = key }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Actions for \(key.label)")
                }
            }
            if let notice = actions.notices[provider.id] {
                InlineNoticeView(notice: notice) { actions.notices[provider.id] = nil }
            }
        }
        .alert("Remove \(keyToRemove?.label ?? "this key")?", isPresented: Binding(get: { keyToRemove != nil }, set: { if !$0 { keyToRemove = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { if let key = keyToRemove { actions.remove(key, of: provider) } }
        } message: {
            Text("VibeRouter forgets this key. It keeps working elsewhere until you delete it at \(provider.title).")
        }
    }
}
