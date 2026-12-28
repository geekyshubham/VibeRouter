import AppKit
import Combine
import Foundation

/// The server this Mac works with. While it answers, it serves the models, reads the limits and
/// renews the sign-ins. While it does not, this Mac does all of that itself.
final class RemoteServer: ObservableObject, @unchecked Sendable {
    static let shared = RemoteServer()

    enum Link: Equatable {
        case notConnected
        /// Before the first answer after a start.
        case checking
        case online
        /// This Mac is not in the server's network. The server may well be running.
        case away
        case down(since: Date)
        /// It answers, but not to this key.
        case refused(String)

        var isOnline: Bool { self == .online }
    }

    /// For views, on the main thread.
    @Published private(set) var link = Link.notConnected
    @Published private(set) var connection: ServerConnection?
    /// When the accounts were last the same in both places.
    @Published private(set) var syncedAt: Date?
    @Published private(set) var syncProblem: String?

    /// Runs on the main thread after the server came or went.
    var onChange: ((_ isOnline: Bool) -> Void)?

    private let lock = NSLock()
    private var current = Link.notConnected
    private var active: ServerConnection?
    private var sharedAccounts: Set<String> = []
    private var loop: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    private static let interval: TimeInterval = 15
    private static let checkTimeout: TimeInterval = 5
    /// Longer than the server needs to restart.
    static let assumeOffAfter: TimeInterval = 120

    // MARK: - Any thread

    var linkNow: Link { lock.withLock { current } }
    /// Nil while this Mac works by itself.
    var route: ServerConnection? { lock.withLock { current.isOnline ? active : nil } }
    var isConfigured: Bool { lock.withLock { active != nil } }

    /// A request could not reach the server.
    func requestFailed() { Task { await self.check() } }

    /// Providers that replace the refresh token with every renewal, and end the login when an old
    /// one comes back. Only one computer may renew these.
    static let rotatingKinds: Set<String> = ["claude", "codex", "xai", "grok", "kimi"]

    /// Whether this Mac has to leave the renewal of an account to the server.
    func renews(_ accountID: String, kind: String, isUsable: Bool, now: Date = Date()) -> Bool {
        let (link, isShared) = lock.withLock { (current, sharedAccounts.contains(accountID)) }
        return isShared && Self.serverRenews(link, kind: kind, isUsable: isUsable, now: now)
    }

    static func serverRenews(_ link: Link, kind: String, isUsable: Bool, now: Date) -> Bool {
        switch link {
        case .notConnected: return false
        case .checking, .online: return true
        case .away, .refused: return rotatingKinds.contains(kind)
        case .down(let since):
            // Its copy is used up once this Mac renews, so only when nothing else keeps the account working.
            return rotatingKinds.contains(kind) && (isUsable || now.timeIntervalSince(since) < assumeOffAfter)
        }
    }

    /// The server has this account and answers.
    func hasOnline(_ accountID: String) -> Bool { lock.withLock { current.isOnline && sharedAccounts.contains(accountID) } }

    func share(_ accountIDs: Set<String>) { lock.withLock { sharedAccounts = accountIDs } }

    func synced(_ problem: String?) {
        DispatchQueue.main.async {
            self.syncProblem = problem
            if problem == nil { self.syncedAt = Date() }
        }
    }

    // MARK: - Connecting

    /// Reads the saved connection and keeps an eye on the server from now on.
    func start() {
        reload()
        if observer == nil {
            observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.requestFailed()
            }
        }
    }

    /// Also after the `viberouter` command changed the connection.
    func reload() {
        let saved = ServerConnection.load()
        guard saved != lock.withLock({ active }) else { return }
        use(saved, link: saved == nil ? .notConnected : .checking)
    }

    /// Checks the address and key, and gives this Mac an access key of its own on the server.
    static func makeConnection(address text: String, consoleKey: String, session: URLSession = AppHTTP.session) async throws -> ServerConnection {
        let address = try ServerConnection.address(from: text)
        let key = consoleKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ServerAPI.Failure.refused(status: 0, message: "Enter the console key of the server.") }
        var connection = ServerConnection(address: address, consoleKey: key, accessKey: "", name: address.host ?? "")
        let api = ServerAPI(connection: connection, session: session)
        let info = try await api.json("GET", "client-info")
        do { try await api.call("GET", "sync/accounts") }
        catch ServerAPI.Failure.refused(404, _) {
            throw ServerAPI.Failure.refused(status: 404, message: "The server has an older VibeRouter that cannot share accounts. Update it first.")
        }
        if let name = info["hostname"] as? String, !name.isEmpty { connection.name = name }
        // Connecting again must not leave another key behind.
        if let before = ServerConnection.load(), before.address == address { connection.accessKey = before.accessKey }
        if connection.accessKey.isEmpty {
            connection.accessKey = "vr-" + (0..<24).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        }
        try await api.call("PATCH", "api-keys", body: ["old": connection.accessKey, "new": connection.accessKey])
        return connection
    }

    func connect(address: String, consoleKey: String) async throws {
        let connection = try await Self.makeConnection(address: address, consoleKey: consoleKey)
        if let before = ServerConnection.load(), before.address != connection.address { ServerConnection.forget() }
        try connection.save()
        use(connection, link: .online)
    }

    func disconnect() async {
        guard let connection = lock.withLock({ active }) else { return }
        ServerConnection.forget()
        use(nil, link: .notConnected)
        _ = try? await ServerAPI(connection: connection).call("DELETE", "api-keys", query: ["value": connection.accessKey], timeout: 5)
    }

    private func use(_ connection: ServerConnection?, link: Link) {
        loop?.cancel()
        lock.withLock {
            active = connection
            sharedAccounts = connection == nil ? [] : AccountSync.State.load().sharedAccounts
        }
        DispatchQueue.main.async {
            self.connection = connection
            self.syncedAt = nil
            self.syncProblem = nil
        }
        set(link, for: connection)
        guard connection != nil else { return }
        loop = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(nanoseconds: UInt64(Self.interval * 1_000_000_000))
            }
        }
    }

    // MARK: - Checking

    /// For a command, which starts and asks at once.
    func firstCheck() async { if linkNow == .checking { await check() } }

    private func check() async {
        guard let connection = lock.withLock({ active }) else { return }
        let api = ServerAPI(connection: connection)
        var found = await Self.probe(api)
        // One lost packet must not move everything back and forth.
        if linkNow.isOnline, found != .online {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            found = await Self.probe(api)
        }
        set(found, for: connection)
    }

    private static func probe(_ api: ServerAPI) async -> Link {
        do {
            _ = try await api.json("GET", "client-info", timeout: checkTimeout)
            return .online
        } catch ServerAPI.Failure.away {
            return .away
        } catch let failure as ServerAPI.Failure {
            if case .refused = failure { return .refused(failure.localizedDescription) }
            return .down(since: Date())
        } catch {
            return .down(since: Date())
        }
    }

    private func set(_ found: Link, for connection: ServerConnection?) {
        let change = lock.withLock { () -> (Link, Link)? in
            guard active == connection else { return nil }
            var next = found
            if case .down = found, case .down = current { next = current }
            defer { current = next }
            return next == current ? nil : (current, next)
        }
        guard let (before, now) = change else { return }
        NSLog("[Server] %@", "\(now)")
        DispatchQueue.main.async {
            self.link = now
            if before.isOnline != now.isOnline { self.onChange?(now.isOnline) }
        }
    }
}
