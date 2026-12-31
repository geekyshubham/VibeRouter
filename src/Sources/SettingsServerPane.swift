import SwiftUI

extension RemoteServer {
    var name: String { connection?.name ?? "The server" }

    var title: String {
        switch link {
        case .notConnected: return "Not connected"
        case .checking: return "Connecting to \(name)"
        case .online: return "Connected to \(name)"
        case .away, .down: return "\(name) is offline"
        case .refused: return "\(name) needs a new key"
        }
    }

    var detail: String {
        switch link {
        case .notConnected: return ""
        case .checking: return "This Mac answers until the server does."
        case .online: return "This is your VibeRouter. The apps on this Mac use its models and accounts."
        case .away: return "This Mac cannot find it, so it answers your apps until then. Check that Tailscale is on."
        case .down: return "This Mac answers your apps until the server is back."
        case .refused(let message): return message + " This Mac answers your apps until then."
        }
    }

    var color: Color {
        switch link {
        case .online: return MenuBarDesign.success
        case .refused: return MenuBarDesign.danger
        case .checking, .away, .down: return MenuBarDesign.warning
        case .notConnected: return Palette.textMuted
        }
    }

    /// For the panel, next to the state of this Mac's own proxy.
    var footer: String? {
        switch link {
        case .notConnected: return nil
        case .checking: return "Connecting to \(name)"
        case .online: return "Connected to \(name)"
        case .away, .down: return "\(name) is offline, this Mac answers"
        case .refused: return "\(name) needs a new key"
        }
    }
}

/// Connects this Mac to the VibeRouter server, which this app is then a client of.
struct SettingsServerPane: View {
    @ObservedObject private var server = RemoteServer.shared
    @State private var address = ""
    @State private var key = ""
    @State private var isConnecting = false
    @State private var isEditing = false
    @State private var problem: String?
    @State private var asksToDisconnect = false

    var body: some View {
        SettingsForm {
            if let connection = server.connection {
                connected(connection)
                if isEditing || isRefused { form(title: "Change the connection") }
            } else {
                form(title: "Connect to a server")
            }
            SettingsGroup {
                SettingLabel("The server is your VibeRouter", "It holds the accounts and answers the requests. This app sets up the apps on this Mac to use its models, and shows its limits.")
                SettingLabel("Accounts", "An account you add on this Mac or on the server is added to the other one too. Removing it removes it in both places.")
                SettingLabel("When the server is off", "This Mac answers your apps with the same accounts, and hands back to the server when it returns.")
            } header: { SettingHeader("How it works") }
        }
        .onAppear { if address.isEmpty { address = server.connection?.address.absoluteString ?? "" } }
        .confirmationDialog("Disconnect from \(server.name)?", isPresented: $asksToDisconnect) {
            Button("Disconnect", role: .destructive) { Task { await server.disconnect(); key = "" } }
        } message: {
            Text("Your accounts stay on this Mac and on the server, but changes are not shared any more.")
        }
    }

    private var isRefused: Bool { if case .refused = server.link { return true }; return false }

    private func connected(_ connection: ServerConnection) -> some View {
        SettingsGroup {
            HStack(spacing: DS.Space.md) {
                PulsingDot(color: server.color, active: server.link.isOnline, size: 7)
                SettingLabel(server.title, server.detail)
                Spacer(minLength: DS.Space.md)
                Button("Open console") { ConsoleOpener.open(connection) }.disabled(!server.link.isOnline)
            }
            CopyRow(title: "Address", value: connection.address.absoluteString)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                HStack(spacing: DS.Space.md) {
                    SettingLabel("Accounts", server.syncProblem ?? syncedText(context.date))
                    Spacer(minLength: DS.Space.md)
                    Button("Sync now") { Task { await AccountSyncRunner.shared.run() } }.disabled(!server.link.isOnline)
                }
            }
            HStack(spacing: DS.Space.md) {
                Button(isEditing ? "Cancel" : "Change…") { isEditing.toggle(); problem = nil }
                Button("Disconnect…") { asksToDisconnect = true }
                Spacer(minLength: 0)
            }
        } header: { SettingHeader("Server") }
    }

    private func syncedText(_ now: Date) -> String {
        guard let at = server.syncedAt else { return server.link.isOnline ? "Being compared with the server." : "Will be compared when the server is back." }
        return "The same in both places, checked \(Freshness.age(at, now: now))."
    }

    private func form(title: String) -> some View {
        SettingsGroup {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                SettingLabel("Address", "What the browser shows when you open the server's console.")
                TextField("Address", text: $address, prompt: Text("https://viberouter.example.ts.net"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .onSubmit(connect)
            }
            VStack(alignment: .leading, spacing: DS.Space.md) {
                SettingLabel("Console key", "The key you sign in to that console with. It is saved on this Mac only.")
                SecureField("Console key", text: $key, prompt: Text("Console key"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(connect)
            }
            HStack(spacing: DS.Space.md) {
                Button(isConnecting ? "Connecting…" : "Connect", action: connect)
                    .buttonStyle(ProminentActionButtonStyle())
                    .disabled(!canConnect)
                if isConnecting { ProgressView().controlSize(.small).accessibilityLabel("Connecting") }
                Spacer(minLength: 0)
            }
            if let problem { InlineNoticeView(notice: InlineNotice(text: problem, isError: true)) { self.problem = nil } }
        } header: { SettingHeader(title) }
    }

    private var canConnect: Bool {
        !isConnecting && ![address, key].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func connect() {
        guard canConnect else { return }
        isConnecting = true
        problem = nil
        Task {
            do {
                try await server.connect(address: address, consoleKey: key)
                key = ""
                isEditing = false
            } catch { problem = error.localizedDescription }
            isConnecting = false
        }
    }
}
