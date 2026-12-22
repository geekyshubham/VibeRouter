// DELETE THIS FILE AT MERGE.
// Stand-ins for the pieces the other agents provide (see CONTRACT.md), so this branch compiles
// and runs on its own. Every name here has a real counterpart; keep none of these.
import AppKit
import SwiftUI

// MARK: PROXY

enum ProxyState: Equatable {
    case stopped, starting, running, restarting(attempt: Int), failed(message: String)
}

@MainActor
final class ProxyController: ObservableObject {
    static let shared = ProxyController()
    @Published private(set) var state: ProxyState = .stopped
    let serverManager = ServerManager()
    let proxy = ThinkingProxy()

    func start() {
        guard state != .starting, state != .running else { return }
        state = .starting
        proxy.start()
        serverManager.start { success in
            DispatchQueue.main.async {
                if !success { self.proxy.stop() }
                self.state = success ? .running : .failed(message: "The proxy could not start.")
            }
        }
    }

    func stop() { stop {} }

    func stop(completion: @escaping () -> Void) {
        proxy.stop()
        serverManager.stop { DispatchQueue.main.async { self.state = .stopped; completion() } }
    }

    func restart() { stop { self.start() } }

    /// Offline renders only.
    func setStateForPreview(_ state: ProxyState) { self.state = state }
}

struct DiagnosticsButton: View {
    var body: some View { Button("Save diagnostics…") {} }
}

@MainActor
enum ConsoleOpener {
    static func open() { NSWorkspace.shared.open(ManagementCredentials.managementHTMLURL) }
}

extension AppSettings {
    /// The console key is always required now. ServerManager and the CLI still name the old switch.
    var requireManagementPassword: Bool {
        get { true }
        set { _ = newValue }
    }
}

extension ServerManager {
    /// INTEGRATION: real version for ServerManager.swift is in the final message.
    func cancelSignIn() {}
}

// MARK: ACCOUNTS

struct SwitchImpact: Equatable {
    var appName: String?
    var appIsRunning = false
    var runningSessions = 0
    var isolatedSessions = 0
    var summary: String?
}

extension NativeSessionManager {
    func switchImpact(for account: AuthAccount) -> SwitchImpact { SwitchImpact() }
}

extension Notification.Name {
    static let accountSwitchSuggested = Notification.Name("VibeRouterAccountSwitchSuggested")
}

// MARK: TOOLS

struct ToolSetupSection: View {
    var body: some View { CLIHarnessSettingsSection(proxyPort: 8317) }
}

struct UninstallSection: View {
    var body: some View { Section("Uninstall") { Button("Uninstall VibeRouter…") {} } }
}

// MARK: USAGE

extension ProviderUsageSnapshot {
    var isStale: Bool { errorMessage != nil && !(windows.isEmpty && subAccounts.isEmpty) }
    var lastError: String? { errorMessage }
}

enum UsageForecast {
    static func runsOutAt(accountID: String, window: RateWindow) -> Date? { nil }
}

// MARK: UPDATES

@MainActor
final class UpdateController: ObservableObject {
    static let shared = UpdateController()
    @Published var available: String?
    var canSelfUpdate: Bool { false }
    func start() {}
    func checkForUpdates() {}
}

struct UpdateRow: View {
    var body: some View {
        HStack { Text("Updates"); Spacer(); Button("Check for updates") {} }
    }
}
