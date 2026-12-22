import Darwin
import Foundation
import Security

/// Claude Code's own login: its Keychain item, the plaintext fallback and the `oauthAccount` in its
/// settings file. Everything here is read, merged and written back, because Claude Code keeps
/// other things in the same places, such as MCP server sign-ins and all of its settings.
struct ClaudeCodeStore {
    /// Settings files that may hold `oauthAccount`. Only files that exist are changed.
    let configURLs: [URL]
    let credentialsURL: URL
    let configDirectory: URL
    var readItem: () -> (data: Data?, status: OSStatus)
    var writeItem: (Data) throws -> Void
    var removeItem: () -> Bool
    var lockTimeout: TimeInterval = 12

    static func live(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ClaudeCodeStore {
        let directory = home.appendingPathComponent(".claude")
        return ClaudeCodeStore(configURLs: [home.appendingPathComponent(".claude.json"),
                                            directory.appendingPathComponent(".claude.json")],
                               configDirectory: directory, service: "Claude Code-credentials")
    }

    /// The login of one instance, which has its own folder and Keychain item.
    static func instance(_ home: InstanceSessions.ClaudeHome) -> ClaudeCodeStore {
        ClaudeCodeStore(configURLs: [home.accountURL], configDirectory: home.configDir, service: home.keychainService)
    }

    private init(configURLs: [URL], configDirectory: URL, service: String) {
        self.init(configURLs: configURLs, credentialsURL: configDirectory.appendingPathComponent(".credentials.json"),
                  configDirectory: configDirectory,
                  readItem: { NativeKeychain.read(service: service, waitingUpTo: 20, fresh: true) },
                  writeItem: { try NativeKeychain.store($0, service: service, account: NSUserName()) },
                  removeItem: { NativeKeychain.delete(service: service, account: NSUserName()) })
    }

    init(configURLs: [URL], credentialsURL: URL, configDirectory: URL,
         readItem: @escaping () -> (data: Data?, status: OSStatus),
         writeItem: @escaping (Data) throws -> Void, removeItem: @escaping () -> Bool) {
        self.configURLs = configURLs
        self.credentialsURL = credentialsURL
        self.configDirectory = configDirectory
        self.readItem = readItem
        self.writeItem = writeItem
        self.removeItem = removeItem
    }

    enum Failure: LocalizedError {
        case unavailable, damagedItem, busy
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Claude Code's login in the Keychain could not be read. Unlock the Keychain, then try again."
            case .damagedItem: return "Claude Code's login in the Keychain is damaged, so it was left as it is. Run /login in Claude Code, then try again."
            case .busy: return "Claude Code is saving its settings. Try again in a moment."
            }
        }
    }

    // MARK: - The session object

    /// What VibeRouter's own Claude sign-in asks for.
    static let defaultScopes = ["user:profile", "user:inference", "user:sessions:claude_code",
                                "user:mcp_servers", "user:file_upload"]

    /// Everything in `claudeAiOauth` except the tokens and their end dates.
    static func sessionDetails(of oauth: [String: Any]) -> [String: Any] {
        oauth.filter { key, _ in
            let name = key.lowercased()
            return !name.contains("token") && !name.contains("expiresat")
        }
    }

    /// The `claudeAiOauth` object for a saved account.
    static func session(from account: [String: Any]) -> [String: Any]? {
        guard let access = AccountCredentialIdentity.value(account, ["access_token"]),
              // Without a refresh token Claude Code would sign out within hours.
              let refresh = AccountCredentialIdentity.value(account, ["refresh_token", TokenRefreshService.parkedRefreshTokenKey])
        else { return nil }
        var oauth = sessionDetails(of: account[ClaudeAccountIdentity.sessionKey] as? [String: Any] ?? [:])
        oauth["accessToken"] = access
        oauth["refreshToken"] = refresh
        if let expiry = TokenRefreshService.accessTokenExpiry(from: account) {
            oauth["expiresAt"] = Int64(expiry.timeIntervalSince1970 * 1000)
        }
        if oauth["scopes"] == nil { oauth["scopes"] = defaultScopes }
        if oauth["subscriptionType"] == nil {
            oauth["subscriptionType"] = AccountCredentialIdentity.value(account, ["subscriptionType", "plan_type"])
        }
        return oauth
    }

    // MARK: - Writing

    /// Sign Claude Code in as another account, or leave every file and the Keychain as they were.
    /// - Parameter newConfig: Contents for the settings file when there is none yet, for a new instance.
    func install(session: [String: Any], account: [String: Any], newConfig: [String: Any]? = nil) throws {
        try locked {
            // Read everything first, so a damaged file stops the switch before anything changed.
            var configs = try configURLs.compactMap { url in try PrivateFile.readJSON(at: url).map { (url, $0) } }
            if configs.isEmpty, let newConfig { configs = [(configURLs[0], newConfig)] }
            try write { item in
                for key in ["access_token", "refresh_token"] { item[key] = nil } // left there by older versions
                item["claudeAiOauth"] = session
                for (key, value) in [("accountUuid", account["accountUuid"]), ("organizationUuid", account["organizationUuid"])] {
                    item[key] = value
                }
            } alsoWriting: { backup in
                for (url, original) in configs {
                    var config = original
                    config["oauthAccount"] = account
                    try backup.keep(url)
                    try PrivateFile.writeJSON(config, to: url)
                }
            }
        }
    }

    /// Give Claude Code a login VibeRouter renewed, only while it still holds the one that was exchanged.
    func updateTokens(from oldRefresh: String, to account: [String: Any]) throws {
        try locked {
            guard let oauth = try item()["claudeAiOauth"] as? [String: Any],
                  oauth["refreshToken"] as? String == oldRefresh,
                  let renewed = Self.session(from: account) else { return }
            try write { item in
                var merged = oauth
                for key in ["accessToken", "refreshToken", "expiresAt"] { merged[key] = renewed[key] }
                item["claudeAiOauth"] = merged
            } alsoWriting: { _ in }
        }
    }

    private func item() throws -> [String: Any] {
        let stored = readItem()
        switch stored.status {
        case errSecItemNotFound: return [:]
        case errSecSuccess:
            guard let data = stored.data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.damagedItem }
            return json
        default: throw Failure.unavailable
        }
    }

    private func write(_ change: (inout [String: Any]) -> Void, alsoWriting: (LoginBackup) throws -> Void) throws {
        let before = readItem()
        var updated = try item()
        change(&updated)
        // Claude Code reads the file only when it has no Keychain item, so an existing one is kept in step.
        var fallback = try PrivateFile.readJSON(at: credentialsURL)
        if fallback != nil { change(&fallback!) }
        let backup = LoginBackup()
        do {
            try writeItem(JSONSerialization.data(withJSONObject: updated, options: [.sortedKeys, .withoutEscapingSlashes]))
            if let fallback {
                try backup.keep(credentialsURL)
                try PrivateFile.writeJSON(fallback, to: credentialsURL)
            }
            try alsoWriting(backup)
        } catch {
            if let data = before.data { try? writeItem(data) } else if before.status == errSecItemNotFound { _ = removeItem() }
            backup.restore()
            throw error
        }
        backup.discard()
    }

    // MARK: - Claude Code's locks

    /// Claude Code guards its settings and its login with lock folders beside them (`<path>.lock`),
    /// which count as abandoned once their date stops moving for ten seconds.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        let paths = Set((configURLs.filter { FileManager.default.fileExists(atPath: $0.path) } + [configDirectory])
            .map { PrivateFile.target(of: $0).path + ".lock" }).sorted()
        let deadline = Date().addingTimeInterval(lockTimeout)
        var held: [String] = []
        defer { held.forEach { rmdir($0) } }
        for path in paths {
            while mkdir(path, 0o755) != 0 {
                // No folder to lock in means there is nothing there to protect.
                if errno == ENOENT { break }
                guard errno == EEXIST else { throw Failure.busy }
                let changed = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
                if let changed, Date().timeIntervalSince(changed) > 15, rmdir(path) == 0 { continue }
                guard Date() < deadline else { throw Failure.busy }
                usleep(100_000)
            }
            if FileManager.default.fileExists(atPath: path) { held.append(path) }
        }
        let owned = held
        let keepAlive = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        keepAlive.schedule(deadline: .now() + 3, repeating: 3)
        keepAlive.setEventHandler { owned.forEach { utimes($0, nil) } }
        keepAlive.resume()
        defer { keepAlive.cancel() }
        return try body()
    }
}
