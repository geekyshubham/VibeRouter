import SwiftUI

/// Settings page: which models the coding tools get, and which tools are connected.
struct ToolSetupSection: View {
    let onOpenServer: () -> Void
    @ObservedObject private var server = RemoteServer.shared
    @State private var models: Int?
    @State private var tools: [CLIHarness] = []
    @State private var followsT3 = false
    @State private var confirmsT3Off = false
    @State private var working = false
    @State private var message: (text: String, isError: Bool)?

    private var isT3Connected: Bool { tools.contains { $0.kind == .t3Code && $0.isConnected } }
    private var visible: [CLIHarness] { tools.filter { $0.isInstalled || $0.isConnected } }

    private var source: (title: String, detail: String) {
        let count = models.map { $0 == 1 ? "1 model" : "\($0) models" } ?? "Models"
        switch server.link {
        case .notConnected:
            return ("\(count) from this Mac", "To use the accounts of a VibeRouter that runs somewhere else, connect to that server.")
        case .online:
            return ("\(count) from \(server.name)", "Every connected app gets the models of the server. New ones appear by themselves.")
        case .checking, .away, .down, .refused:
            return ("\(server.name) cannot be used right now", "This Mac answers your apps until it can. They keep the server's list of models.")
        }
    }

    var body: some View {
        SettingsGroup {
            HStack(spacing: DS.Space.md) {
                PulsingDot(color: server.link == .notConnected ? MenuBarDesign.success : server.color, active: server.link.isOnline, size: 7)
                SettingLabel(source.title, source.detail)
                Spacer(minLength: DS.Space.md)
                Button(server.link == .notConnected ? "Connect to a server" : "Server", action: onOpenServer)
            }
        } header: { SettingHeader("Models for your apps") }
        .onChange(of: server.link) { _ in Task { await reload() } }

        SettingsGroup {
            ForEach(visible) { tool in row(tool) }
            if visible.isEmpty {
                Text("No supported coding tools found. Install Claude Code, T3 Code, Codex, OpenCode, Gemini CLI or Droid, then press Look Again.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
            if followsT3, !isT3Connected { t3Switch }
            HStack {
                Button("Look Again") { Task { await reload() } }
                Spacer()
                if working { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                if visible.filter({ !$0.isConnected }).count > 1 {
                    Button("Connect All") { connectAll() }
                }
            }
            .disabled(working)
            if let message {
                Label(message.text, systemImage: message.isError ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(DS.Font.label)
                    .foregroundStyle(message.isError ? MenuBarDesign.warning : MenuBarDesign.success)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            SettingHeader("Apps")
        } footer: {
            Text("Disconnect takes out what VibeRouter added and leaves the rest of the app's settings as they are.")
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
        }
        .task { await reload() }
        .confirmationDialog("T3 Code is using VibeRouter now", isPresented: $confirmsT3Off) {
            Button("Disconnect and End Sessions", role: .destructive) { setT3(false, confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disconnecting changes T3 Code's settings, which ends its running sessions that use VibeRouter.")
        }
    }

    private func row(_ tool: CLIHarness) -> some View {
        HStack(spacing: DS.Space.md) {
            Image(systemName: tool.kind.systemImage)
                .font(DS.Font.size(14))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.kind.displayName).font(DS.Font.body).foregroundStyle(Palette.text)
                if tool.isConnected {
                    Text("Connected to VibeRouter").font(DS.Font.label).foregroundStyle(MenuBarDesign.success)
                }
                Text(tool.detail)
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button(tool.isConnected ? "Disconnect" : "Connect") {
                if !tool.isConnected {
                    perform { try CLIHarnessAutoconfigure.autoconfigure(tool.kind) }
                } else if tool.kind == .t3Code {
                    setT3(false, confirmed: false)
                } else {
                    perform { try CLIHarnessAutoconfigure.disconnect(tool.kind) }
                }
            }
            .disabled(working)
            .accessibilityLabel(tool.isConnected
                ? "Disconnect \(tool.kind.displayName) from VibeRouter"
                : "Connect \(tool.kind.displayName) to VibeRouter")
        }
    }

    private var t3Switch: some View {
        Toggle(isOn: Binding(get: { followsT3 }, set: { setT3($0, confirmed: false) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Keep T3 Code up to date")
                Text("Updates the models of T3 Code providers that use VibeRouter, and names its Antigravity provider after your active account. VibeRouter waits until T3 Code is not using the proxy.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(working)
    }

    private func setT3(_ enabled: Bool, confirmed: Bool) {
        if !enabled, !confirmed, !ProxyActivity.isQuiet(for: CLIHarnessAutoconfigure.t3QuietSeconds) {
            confirmsT3Off = true
            return
        }
        perform {
            guard enabled else { return try CLIHarnessAutoconfigure.disconnect(.t3Code) }
            try T3Settings.setEnabled(true)
            return "T3 Code will be updated when it is not using the proxy."
        }
    }

    private func connectAll() {
        perform {
            let result = CLIHarnessAutoconfigure.autoconfigureAll()
            guard result.failed.isEmpty else { throw Problem(errorDescription: (result.failed + result.ok).joined(separator: "\n")) }
            return result.ok.joined(separator: "\n")
        }
    }

    private struct Problem: LocalizedError { let errorDescription: String? }

    private func perform(_ work: @escaping () throws -> String) {
        working = true
        message = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try work() } }.value
            switch result {
            case .success(let text): message = (text, false)
            case .failure(let error): message = (error.localizedDescription, true)
            }
            working = false
            await reload()
        }
    }

    private func reload() async {
        let found = await Task.detached(priority: .userInitiated) {
            (CLIHarnessAutoconfigure.discover(), T3Settings.isEnabled(), CLIHarnessAutoconfigure.modelCount())
        }.value
        (tools, followsT3, models) = found
    }
}
