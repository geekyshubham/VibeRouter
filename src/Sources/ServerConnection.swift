import Foundation

/// Another computer that runs VibeRouter all day, such as a Raspberry Pi.
struct ServerConnection: Codable, Equatable {
    /// Scheme, host and port only.
    var address: URL
    var consoleKey: String
    /// This Mac's own access key on the server, for requests to models.
    var accessKey: String
    /// What the server calls itself.
    var name: String

    var host: String { address.host ?? "" }
    var port: UInt16 { UInt16(exactly: address.port ?? 0).flatMap { $0 == 0 ? nil : $0 } ?? (usesTLS ? 443 : 80) }
    var usesTLS: Bool { address.scheme == "https" }
    var hostHeader: String { address.port.map { "\(host):\($0)" } ?? host }
    var consolePage: URL { address.appendingPathComponent("management.html") }

    // MARK: - Address

    enum AddressError: LocalizedError, Equatable {
        case invalid, notPrivate
        var errorDescription: String? {
            switch self {
            case .invalid: return "Enter the address of the console, such as https://viberouter.example.ts.net."
            case .notPrivate: return "This address starts with http://, so your keys could be read on the way. Use the https:// address."
            }
        }
    }

    /// Accepts what the browser shows for the console, and an address without https://.
    static func address(from text: String) throws -> URL {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { throw AddressError.invalid }
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65_535).contains($0) }) ?? true else { throw AddressError.invalid }
        guard scheme == "https" || isPrivate(host) else { throw AddressError.notPrivate }
        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host
        clean.port = parts.port
        guard let url = clean.url else { throw AddressError.invalid }
        return url
    }

    /// This Mac itself, or a Tailscale network, which encrypts everything.
    private static func isPrivate(_ host: String) -> Bool {
        if ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) || host.hasSuffix(".ts.net") { return true }
        let numbers = host.split(separator: ".").compactMap { Int($0) }
        return numbers.count == 4 && numbers[0] == 100 && (64...127).contains(numbers[1]) && host.split(separator: ".").count == 4
    }

    // MARK: - Storage

    /// Not in the accounts folder, whose files are all read as accounts.
    static var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VibeRouter/server")
    private static var file: URL { folder.appendingPathComponent("connection.json") }

    static func load() -> ServerConnection? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(ServerConnection.self, from: data)
    }

    func save() throws {
        try PrivateFile.makeFolder(Self.folder)
        try PrivateFile.write(JSONEncoder().encode(self), to: Self.file)
    }

    /// Forgets the server and what was in step with it. The accounts stay.
    static func forget() { try? FileManager.default.removeItem(at: folder) }
}

/// The management API of the server.
struct ServerAPI {
    enum Failure: LocalizedError {
        /// The name could not be looked up, so this Mac is not in the server's network.
        case away
        case down
        /// The server's own words.
        case refused(status: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .away: return "This Mac could not find the server. Check the address, and that Tailscale is on."
            case .down: return "The server did not answer. Check that it is on."
            case .refused(401, _): return "The server did not accept this console key."
            case .refused(_, let message): return message
            }
        }
    }

    let connection: ServerConnection
    var session: URLSession = AppHTTP.session

    @discardableResult
    func call(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil, timeout: TimeInterval = 15) async throws -> Data {
        var link = URLComponents(url: connection.address.appendingPathComponent("v0/management/" + path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            link.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // URLComponents leaves "+" alone, and servers read it as a space.
            link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: link.url!, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(connection.consoleKey)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch let error as URLError { throw Self.failure(error) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            // Tailscale answers for a server whose VibeRouter is not running.
            if message == nil, [502, 503, 504].contains(status) { throw Failure.down }
            throw Failure.refused(status: status, message: message ?? "This address does not answer like a VibeRouter server.")
        }
        return data
    }

    func json(_ method: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 15) async throws -> [String: Any] {
        let data = try await call(method, path, body: body, timeout: timeout)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.refused(status: 200, message: "This address does not answer like a VibeRouter server.")
        }
        return json
    }

    static func failure(_ error: URLError) -> Failure {
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return .away
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return .refused(status: 0, message: "The connection to the server is not secure, so nothing was sent.")
        default:
            return .down
        }
    }
}
