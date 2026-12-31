import AppKit

/// Opens the web console already signed in. The backend gives out a ticket that works once and for a
/// minute, so the management key itself never appears in the browser.
enum ConsoleOpener {
    /// The console of the server while this Mac uses it, else the one of this Mac.
    static func open(_ server: ServerConnection? = RemoteServer.shared.route) {
        Task {
            let url: URL
            if let server { url = await signedInURL(page: server.consolePage, key: server.consoleKey) } else { url = await signedInURL() }
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        }
    }

    /// Falls back to the page itself, which asks for the key, when there is no ticket.
    static func signedInURL(
        page: URL = ManagementCredentials.managementHTMLURL,
        key: String = ManagementCredentials.secretKey,
        session: URLSession = AppHTTP.session
    ) async -> URL {
        var request = URLRequest(url: page.deletingLastPathComponent().appendingPathComponent("v0/management/login-ticket"), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let ticket = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["ticket"] as? String, !ticket.isEmpty,
              var link = URLComponents(url: page, resolvingAgainstBaseURL: false) else {
            NSLog("[Console] No sign-in ticket; opening the page without one")
            return page
        }
        // After the #, so the browser does not send it with the request and no server logs it.
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        link.percentEncodedFragment = "ticket=" + (ticket.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        return link.url ?? page
    }
}
