import AppKit
import Network
import SwiftUI

extension ProxyState {
    var isRunning: Bool { if case .running = self { return true }; return false }

    var isBusy: Bool {
        switch self {
        case .starting, .restarting: return true
        default: return false
        }
    }

    var failure: String? { if case .failed(let message) = self { return message }; return nil }

    var title: String {
        switch self {
        case .stopped: return "Proxy is off"
        case .starting: return "Proxy is starting"
        case .running: return "Proxy is on"
        case .restarting(let attempt): return attempt > 1 ? "Proxy is restarting (try \(attempt))" : "Proxy is restarting"
        case .failed: return "Proxy did not start"
        }
    }

    var color: Color {
        switch self {
        case .running: return MenuBarDesign.success
        case .starting, .restarting: return MenuBarDesign.warning
        case .failed: return MenuBarDesign.danger
        case .stopped: return Palette.textMuted
        }
    }
}

/// Start, stop and quit, with a question first when that would cut off a tool.
@MainActor
enum ProxyActions {
    static var address: String { "http://localhost:\(ProxyPorts.client)" }

    /// A request that is still being answered sends data at least this often.
    static var requestsAreRunning: Bool { !ProxyActivity.isQuiet(for: 20) }

    static func stop() {
        guard mayInterrupt("Stop the proxy?", action: "Stop") else { return }
        ProxyController.shared.stop()
    }

    static func restart() {
        guard mayInterrupt("Restart the proxy?", action: "Restart") else { return }
        ProxyController.shared.restart()
    }

    static func mayInterrupt(_ question: String, action: String) -> Bool {
        guard ProxyController.shared.state.isRunning, requestsAreRunning else { return true }
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "A tool is using VibeRouter right now. Its answer will be cut off."
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// The labelled Start, Stop or Retry button.
struct ProxyToggleButton: View {
    @ObservedObject private var proxy = ProxyController.shared

    var body: some View {
        switch proxy.state {
        case .running, .starting, .restarting:
            Button("Stop") { ProxyActions.stop() }
                .buttonStyle(SoftActionButtonStyle())
                .accessibilityLabel("Stop the proxy")
        case .stopped:
            Button("Start") { proxy.start() }
                .buttonStyle(ProminentActionButtonStyle())
                .accessibilityLabel("Start the proxy")
        case .failed:
            Button("Retry") { proxy.start() }
                .buttonStyle(ProminentActionButtonStyle())
                .accessibilityLabel("Try to start the proxy again")
        }
    }
}

struct ProxyFailureCard: View {
    @ObservedObject private var proxy = ProxyController.shared

    var body: some View {
        if let message = proxy.state.failure {
            HStack(alignment: .top, spacing: DS.Space.md) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(MenuBarDesign.danger)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Proxy did not start")
                        .font(DS.Font.rowStrong)
                        .foregroundStyle(Palette.text)
                    Text(message)
                        .font(DS.Font.label)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button("Retry") { proxy.start() }
                    .buttonStyle(ProminentActionButtonStyle())
            }
            .font(DS.Font.row)
            .padding(MenuBarDesign.cardPadding)
            .cardSurface(tint: MenuBarDesign.danger)
        }
    }
}

/// Whether this Mac has a network, so old numbers can say why they are old.
@MainActor
final class NetworkStatus: ObservableObject {
    static let shared = NetworkStatus()
    @Published var isOnline = true
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let online = path.status != .unsatisfied
            Task { @MainActor in
                if NetworkStatus.shared.isOnline != online { NetworkStatus.shared.isOnline = online }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.viberouter.network-status"))
    }
}
