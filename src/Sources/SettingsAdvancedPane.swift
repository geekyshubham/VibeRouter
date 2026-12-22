import SwiftUI

/// The proxy and everything only some people need.
struct SettingsAdvancedPane: View {
    @ObservedObject var serverManager: ServerManager
    @ObservedObject private var proxy = ProxyController.shared
    @ObservedObject private var actions = AccountActions.shared
    @State private var acceptsSharedKey = LocalAPIKey.acceptsLegacyShared

    var body: some View {
        Form {
            Section {
                HStack(spacing: DS.Space.md) {
                    PulsingDot(color: proxy.state.color, active: proxy.state != .stopped, size: 7)
                    SettingLabel(proxy.state.title, proxy.state.failure ?? "Tools on this Mac reach your accounts through it.")
                    Spacer(minLength: DS.Space.md)
                    if proxy.state.isRunning {
                        Button("Restart") { ProxyActions.restart() }.buttonStyle(SoftActionButtonStyle())
                    }
                    ProxyToggleButton()
                }
                CopyRow(title: "Address", value: ProxyActions.address)
                SecretRow(title: "Access key", detail: "Tools send this key to use the proxy.", value: LocalAPIKey.current)
                Toggle(isOn: Binding(
                    get: { acceptsSharedKey },
                    set: {
                        LocalAPIKey.acceptsLegacyShared = $0
                        acceptsSharedKey = LocalAPIKey.acceptsLegacyShared
                        // The backend has its own list of accepted keys.
                        serverManager.refreshAuthBackedConfiguration()
                    }
                )) {
                    SettingLabel("Also accept the old key “\(LocalAPIKey.legacyShared)”",
                                 "Every older install had the same key. Turn this off once your tools use the access key above.")
                }
                if let problem = serverManager.configErrorMessage {
                    InlineNoticeView(notice: InlineNotice(text: "Your config file has a mistake, so its settings are not used.", isError: true, details: problem))
                }
            } header: { SettingHeader("Proxy") }

            ToolSetupSection()

            Section {
                HStack {
                    SettingLabel("Console", "Models, requests and logs, in your browser.")
                    Spacer(minLength: DS.Space.md)
                    Button("Open") { ConsoleOpener.open() }
                        .disabled(!proxy.state.isRunning)
                        .accessibilityLabel("Open the console")
                }
                SecretRow(title: "Console key", detail: "Only needed when the console asks for it.", value: ManagementCredentials.secretKey)
            } header: { SettingHeader("Console") }

            Section {
                HStack {
                    SettingLabel("Renew every sign-in now", "VibeRouter already does this before they end.")
                    Spacer(minLength: DS.Space.md)
                    Button(actions.busy.contains(AccountActions.renewAllKey) ? "Renewing…" : "Renew all") { actions.renewAll() }
                        .disabled(actions.busy.contains(AccountActions.renewAllKey))
                }
                if let notice = actions.notices[AccountActions.renewAllKey] {
                    InlineNoticeView(notice: notice) { actions.notices[AccountActions.renewAllKey] = nil }
                }
                HStack {
                    SettingLabel("Accounts folder", "Contains your sign-ins. Do not share these files.")
                    Spacer(minLength: DS.Space.md)
                    Button("Open") { NSWorkspace.shared.open(LocalAPIKey.directory) }
                        .accessibilityLabel("Open the accounts folder")
                }
                VercelGatewayRow(serverManager: serverManager)
            } header: { SettingHeader("Accounts") }

            Section {
                UpdateRow()
                HStack {
                    SettingLabel("Diagnostics", "A file to attach when you report a problem. It has no keys or sign-ins.")
                    Spacer(minLength: DS.Space.md)
                    DiagnosticsButton()
                }
                HStack(spacing: DS.Space.lg) {
                    Button("About VibeRouter") { AboutWindowController.show() }
                    Link("Releases", destination: URL(string: "https://github.com/Geekyshubham/VibeRouter/releases")!)
                    Link("Report a problem", destination: URL(string: "https://github.com/Geekyshubham/VibeRouter/issues")!)
                }
                .foregroundStyle(Palette.accent)
                .buttonStyle(.plain)
                .font(DS.Font.row)
            } header: { SettingHeader("Help") }

            UninstallSection()
        }
        .settingsForm()
    }
}

/// A value with a Copy button that says when it worked.
struct CopyRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: DS.Space.md) {
            SettingLabel(title)
            Spacer(minLength: DS.Space.md)
            Text(value)
                .font(DS.Font.row.monospaced())
                .foregroundStyle(Palette.textSecondary)
                .textSelection(.enabled)
            CopyButton(value: value, name: title)
        }
    }
}

struct CopyButton: View {
    let value: String
    let name: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : "Copy") {
            AccountActions.copy(value)
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            }
        }
        .accessibilityLabel(copied ? "Copied" : "Copy \(name.lowercased())")
    }
}

/// A key that stays hidden until asked for.
struct SecretRow: View {
    let title: String
    let detail: String
    let value: String
    @State private var isShown = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(spacing: DS.Space.md) {
                SettingLabel(title, detail)
                Spacer(minLength: DS.Space.md)
                Button(isShown ? "Hide" : "Show") { isShown.toggle() }
                    .accessibilityLabel(isShown ? "Hide \(title.lowercased())" : "Show \(title.lowercased())")
                CopyButton(value: value, name: title)
            }
            if isShown {
                Text(value)
                    .font(DS.Font.label.monospaced())
                    .foregroundStyle(Palette.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Sends Claude requests through Vercel. Nothing changes until Save.
private struct VercelGatewayRow: View {
    @ObservedObject var serverManager: ServerManager
    @State private var key = ""
    @State private var saved = false

    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Toggle(isOn: $serverManager.vercelGatewayEnabled) {
                SettingLabel("Send Claude requests through Vercel AI Gateway", "Needs a key from vercel.com.")
            }
            if serverManager.vercelGatewayEnabled {
                HStack(spacing: DS.Space.md) {
                    SecureField("Vercel key", text: $key, prompt: Text("Vercel key"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .onSubmit(save)
                    Button("Save", action: save)
                        .disabled(trimmed == serverManager.vercelApiKey)
                }
                if saved {
                    InlineNoticeView(notice: InlineNotice(text: trimmed.isEmpty ? "Removed the key." : "Saved."))
                } else if serverManager.vercelApiKey.isEmpty {
                    Text("Claude requests go straight to Claude until you save a key.")
                        .font(DS.Font.label)
                        .foregroundStyle(MenuBarDesign.warning)
                }
            }
        }
        .onAppear { key = serverManager.vercelApiKey }
        .onChange(of: key) { if $0 != serverManager.vercelApiKey { saved = false } }
    }

    private func save() {
        serverManager.vercelApiKey = trimmed
        key = trimmed
        saved = true
    }
}
