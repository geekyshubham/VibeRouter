import AppKit
import CryptoKit
import Foundation
import SQLite3

/// The Claude desktop app signs in with a claude.ai cookie, not the OAuth login
/// Claude Code uses. VibeRouter keeps each account's desktop login and swaps it in
/// while the app is closed. Cookies stay encrypted with the app's own Keychain key,
/// so VibeRouter never reads that key.
struct ClaudeDesktopSession {
    let appSupport: URL
    let vault: URL

    static let live = ClaudeDesktopSession(
        appSupport: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude"),
        vault: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VibeRouter/claude-desktop-sessions")
    )

    static let bundleIDs = ["com.anthropic.claudefordesktop", "com.anthropic.claude"]
    static let accountUuidKey = "account_uuid"
    private static let sessionCookie = "sessionKey"
    private static let configAccountKey = "lastKnownAccountUuid"
    private static let configTokenPrefix = "oauth:"
    private static let hostFilter = "(host_key = 'claude.ai' OR host_key LIKE '%.claude.ai')"

    enum Outcome: Equatable {
        case restored
        case needsSignIn
    }

    enum CookieValue: Codable, Equatable {
        case int(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
        case null
    }

    struct Snapshot: Codable, Equatable {
        var accountUuid: String
        var cookieSchemaVersion: Int
        var cookies: [[String: CookieValue]]
        var config: [String: String]
        var capturedAt: Date
    }

    enum Failure: LocalizedError {
        case database(String)
        var errorDescription: String? {
            switch self {
            case .database(let message): return "Claude app cookies: \(message)"
            }
        }
    }

    var cookiesURL: URL { appSupport.appendingPathComponent("Cookies") }
    var configURL: URL { appSupport.appendingPathComponent("config.json") }
    var journalURL: URL { appSupport.appendingPathComponent("config.json.journal") }

    static var isAppRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier.map(bundleIDs.contains) ?? false
        }
    }

    // MARK: - Switch

    /// Save the app's current login under its account, then load `accountUuid`'s.
    /// Call only while the Claude app is closed.
    func switchTo(accountUuid: String) throws -> Outcome {
        guard FileManager.default.fileExists(atPath: cookiesURL.path) else { return .needsSignIn }
        try capture()
        return try restore(accountUuid: accountUuid) ? .restored : .needsSignIn
    }

    @discardableResult
    func capture() throws -> Snapshot? {
        guard let uuid = currentAccountUuid(), isSignedIn() else { return nil }
        let snapshot = Snapshot(
            accountUuid: uuid,
            cookieSchemaVersion: try cookieSchemaVersion(),
            cookies: try readCookies(),
            config: tokenConfig(loadConfig()),
            capturedAt: Date()
        )
        try save(snapshot)
        return snapshot
    }

    /// False when no usable login is saved; the app is then left signed out.
    func restore(accountUuid: String) throws -> Bool {
        guard let snapshot = savedSnapshot(for: accountUuid),
              snapshot.cookies.contains(where: { $0["name"] == .text(Self.sessionCookie) }),
              try snapshot.cookieSchemaVersion == cookieSchemaVersion()
        else {
            try signOut()
            return false
        }
        try replaceCookies(with: snapshot.cookies)
        var config = loadConfig().filter { !$0.key.hasPrefix(Self.configTokenPrefix) }
        config.merge(snapshot.config) { _, saved in saved }
        config[Self.configAccountKey] = accountUuid
        try writeConfig(config)
        return true
    }

    func signOut() throws {
        try replaceCookies(with: [])
        let config = loadConfig()
        let kept = config.filter { !$0.key.hasPrefix(Self.configTokenPrefix) }
        if kept.count != config.count { try writeConfig(kept) }
    }

    func isSignedIn() -> Bool {
        (try? withDatabase(readOnly: true) { db in
            try Self.query(db, "SELECT 1 FROM cookies WHERE \(Self.hostFilter) AND name = '\(Self.sessionCookie)' LIMIT 1").isEmpty == false
        }) ?? false
    }

    func currentAccountUuid() -> String? {
        (loadConfig()[Self.configAccountKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: - Vault

    func savedSnapshot(for accountUuid: String) -> Snapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: vaultFile(accountUuid))).flatMap { try? decoder.decode(Snapshot.self, from: $0) }
    }

    private func save(_ snapshot: Snapshot) throws {
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let url = vaultFile(snapshot.accountUuid)
        try encoder.encode(snapshot).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func vaultFile(_ accountUuid: String) -> URL {
        let safe = accountUuid.lowercased().filter { $0.isHexDigit || $0 == "-" }
        return vault.appendingPathComponent("\(safe.isEmpty ? "unknown" : safe).json")
    }

    // MARK: - config.json

    /// The app writes the next config into the journal first; a journal whose base
    /// hash matches config.json is that newer, not yet applied, config.
    func loadConfig() -> [String: Any] {
        let current = (try? Data(contentsOf: configURL)) ?? Data()
        if let journal = try? Data(contentsOf: journalURL),
           let newline = journal.firstIndex(of: UInt8(ascii: "\n")) {
            let header = String(decoding: journal[..<newline], as: UTF8.self).split(separator: " ")
            let body = journal[journal.index(after: newline)...]
            if header.count >= 2, header[0] == Self.sha256(Data(body)), header[1] == Self.sha256(current),
               let pending = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] {
                return pending
            }
        }
        return (try? JSONSerialization.jsonObject(with: current) as? [String: Any]) ?? [:]
    }

    private func writeConfig(_ config: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: configURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        try? FileManager.default.removeItem(at: journalURL)
    }

    private func tokenConfig(_ config: [String: Any]) -> [String: String] {
        config.reduce(into: [:]) { out, entry in
            if entry.key.hasPrefix(Self.configTokenPrefix), let value = entry.value as? String { out[entry.key] = value }
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Cookies

    private func cookieSchemaVersion() throws -> Int {
        try withDatabase(readOnly: true) { db in
            guard case .text(let text)? = try Self.query(db, "SELECT value FROM meta WHERE key = 'version'").first?["value"],
                  let version = Int(text) else { return 0 }
            return version
        }
    }

    private func readCookies() throws -> [[String: CookieValue]] {
        try withDatabase(readOnly: true) { db in
            try Self.query(db, "SELECT * FROM cookies WHERE \(Self.hostFilter)")
        }
    }

    private func replaceCookies(with rows: [[String: CookieValue]]) throws {
        guard FileManager.default.fileExists(atPath: cookiesURL.path) else { return }
        try withDatabase(readOnly: false) { db in
            try Self.exec(db, "BEGIN IMMEDIATE")
            do {
                try Self.exec(db, "DELETE FROM cookies WHERE \(Self.hostFilter)")
                let columns = Set(try Self.query(db, "PRAGMA table_info(cookies)").compactMap { row -> String? in
                    if case .text(let name)? = row["name"] { return name }
                    return nil
                })
                for row in rows {
                    try Self.insert(db, row.filter { columns.contains($0.key) })
                }
                try Self.exec(db, "COMMIT")
            } catch {
                try? Self.exec(db, "ROLLBACK")
                throw error
            }
        }
    }

    private func withDatabase<T>(readOnly: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(cookiesURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw Failure.database("could not open \(cookiesURL.lastPathComponent)")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)
        return try body(db)
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func query(_ db: OpaquePointer, _ sql: String) throws -> [[String: CookieValue]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Failure.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [[String: CookieValue]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: CookieValue] = [:]
            for index in 0..<sqlite3_column_count(stmt) {
                row[String(cString: sqlite3_column_name(stmt, index))] = value(stmt, index)
            }
            rows.append(row)
        }
        return rows
    }

    private static func value(_ stmt: OpaquePointer?, _ index: Int32) -> CookieValue {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_INTEGER: return .int(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, index))
        case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(stmt, index)))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(stmt, index))
            guard count > 0, let bytes = sqlite3_column_blob(stmt, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }

    private static func insert(_ db: OpaquePointer, _ row: [String: CookieValue]) throws {
        let columns = row.keys.sorted()
        guard !columns.isEmpty else { return }
        let sql = "INSERT OR REPLACE INTO cookies (\(columns.map { "\"\($0)\"" }.joined(separator: ","))) VALUES (\(Array(repeating: "?", count: columns.count).joined(separator: ",")))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Failure.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, column) in columns.enumerated() {
            let index = Int32(offset + 1)
            switch row[column] ?? .null {
            case .int(let number): sqlite3_bind_int64(stmt, index, number)
            case .real(let number): sqlite3_bind_double(stmt, index, number)
            case .text(let text): sqlite3_bind_text(stmt, index, text, -1, transient)
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(data.count), transient) }
            case .null: sqlite3_bind_null(stmt, index)
            }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Failure.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Account identity

    /// claude.ai account UUID of a VibeRouter Claude account, cached on its file.
    static func accountUuid(for authFile: URL) async -> String? {
        guard let payload = NativeUsageFetcher.readAuthPayload(at: authFile) else { return nil }
        if let cached = payload[accountUuidKey] as? String, !cached.isEmpty { return cached }
        guard let access = AccountCredentialIdentity.access(TokenRefreshService.flattenedAuth(payload)),
              let uuid = await fetchProfileAccountUuid(accessToken: access) else { return nil }
        if var fresh = NativeUsageFetcher.readAuthPayload(at: authFile) {
            fresh[accountUuidKey] = uuid
            _ = NativeUsageFetcher.writeAuthPayload(fresh, to: authFile)
        }
        return uuid
    }

    private static func fetchProfileAccountUuid(accessToken: String) async -> String? {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/profile") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = json["account"] as? [String: Any],
              let uuid = account["uuid"] as? String, !uuid.isEmpty
        else { return nil }
        return uuid
    }
}
