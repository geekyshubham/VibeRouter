import SwiftUI

/// Settings section: connect coding tools to VibeRouter, disconnect them, and the T3 Code switch.
struct ToolSetupSection: View {
    @State private var tools: [CLIHarness] = []
    @State private var hasT3 = false
    @State private var followsT3 = false
    @State private var confirmsT3Off = false
    @State private var working = false
    @State private var message: (text: String, isError: Bool)?

    private var visible: [CLIHarness] { tools.filter { $0.isInstalled || $0.isConnected } }

    var body: some View {
        SettingsGroup {
            ForEach(visible) { tool in row(tool) }
            if visible.isEmpty {
                Text("No supported coding tools found. Install Claude Code, Codex, OpenCode, Gemini CLI or Droid, then press Look Again.")
                    .font(DS.Font.label)
                    .foregroundStyle(Palette.textSecondary)
            }
            if hasT3 { t3Switch }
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
            SettingHeader("Coding tools")
        } footer: {
            Text("Disconnect takes out what VibeRouter added and leaves the rest of the tool's settings as they are.")
                .font(DS.Font.label)
                .foregroundStyle(Palette.textSecondary)
        }
        .task { await reload() }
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
                tool.isConnected
                    ? perform { try CLIHarnessAutoconfigure.disconnect(tool.kind) }
                    : perform { try CLIHarnessAutoconfigure.autoconfigure(tool.kind) }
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
        .confirmationDialog("T3 Code is using VibeRouter now", isPresented: $confirmsT3Off) {
            Button("Turn Off and End Sessions", role: .destructive) { setT3(false, confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Turning this off changes T3 Code's settings, which ends its running sessions that use VibeRouter.")
        }
    }

    private func setT3(_ enabled: Bool, confirmed: Bool) {
        if !enabled, !confirmed, !ProxyActivity.isQuiet(for: CLIHarnessAutoconfigure.t3QuietSeconds) {
            confirmsT3Off = true
            return
        }
        followsT3 = enabled
        perform {
            try T3Settings.setEnabled(enabled)
            return enabled ? "T3 Code will be updated when it is not using the proxy." : "VibeRouter's entries are out of T3 Code's settings."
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
            (CLIHarnessAutoconfigure.discover(), T3Settings.isInstalled(), T3Settings.isEnabled())
        }.value
        (tools, hasT3, followsT3) = found
    }
}
