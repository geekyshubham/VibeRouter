import AppKit
import Foundation

/// Finishes a browser sign-in done on another computer. That browser's redirect to
/// `localhost` cannot reach this Mac, so the user pastes its address and VibeRouter
/// delivers it to the sign-in that is waiting here. Only this Mac's loopback is contacted.
enum OAuthCallbackPaste {
    enum Failure: Error, Equatable {
        case notCallback
        case otherSignIn
    }

    /// The loopback URL to deliver `pasted` to, or why it does not belong to `authLink`.
    static func localTarget(pasted: String, authLink: String) -> Result<URL, Failure> {
        guard let pastedURL = URLComponents(string: pasted.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["localhost", "127.0.0.1", "::1", "[::1]"].contains(pastedURL.host?.lowercased() ?? ""),
              let state = value("state", in: pastedURL),
              value("code", in: pastedURL) != nil || value("error", in: pastedURL) != nil
        else { return .failure(.notCallback) }

        guard let link = URLComponents(string: authLink),
              value("state", in: link) == state,
              let redirect = value("redirect_uri", in: link).flatMap(URLComponents.init(string:)),
              let port = redirect.port,
              pastedURL.port == port,
              pastedURL.path == redirect.path
        else { return .failure(.otherSignIn) }

        var target = URLComponents()
        target.scheme = "http"
        target.host = "127.0.0.1"
        target.port = port
        target.path = redirect.path
        target.percentEncodedQuery = pastedURL.percentEncodedQuery
        return target.url.map(Result.success) ?? .failure(.notCallback)
    }

    /// Nil when the waiting sign-in accepted the address, otherwise a message for the user.
    static func deliver(_ url: URL) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return status < 400 ? nil : "The sign-in on this Mac rejected that address (HTTP \(status)). Get a new link and try again."
        } catch {
            return "No sign-in is waiting on this Mac any more. Start Add Account again, then paste the new address."
        }
    }

    @MainActor
    static func prompt(authLink: String) {
        let alert = NSAlert()
        alert.messageText = "Finish a sign-in from another computer"
        alert.informativeText = "After you approve on the other computer, its browser opens a localhost page that fails to load. Copy that page's full address and paste it here."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "http://localhost:…/…?state=…&code=…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Finish Sign-In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        switch localTarget(pasted: field.stringValue, authLink: authLink) {
        case .failure(.notCallback):
            show("That isn't a sign-in address. Paste the full address that starts with http://localhost and contains code= and state=.")
        case .failure(.otherSignIn):
            show("That address belongs to a different sign-in link. Use the address from the link VibeRouter just copied, or start again.")
        case .success(let target):
            Task {
                if let message = await deliver(target) {
                    await MainActor.run { show(message) }
                }
            }
        }
    }

    private static func value(_ name: String, in components: URLComponents) -> String? {
        components.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }

    @MainActor
    private static func show(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn't finish sign-in"
        alert.informativeText = message
        alert.runModal()
    }
}
