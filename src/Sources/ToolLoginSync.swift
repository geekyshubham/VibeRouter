import Foundation

/// Logins VibeRouter shares with other tools on this Mac.
///
/// An imported login is one login in two places. Whoever renews it makes the other copy useless, and
/// using that copy ends the login for both. So before renewing, VibeRouter takes a newer copy from the
/// tool, and after renewing it writes the new tokens back.
enum ToolLoginSync {
    struct Copy {
        let name: String
        let read: () -> [String: Any]?
        let write: (_ renewed: [String: Any], _ replacing: String) -> Bool
    }

    static func copies(kind: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Copy] {
        switch kind {
        case "codex": return openCode(provider: "openai", type: "codex", home: home)
        case "xai", "grok": return [grok(home.appendingPathComponent(".grok/auth.json"))] + openCode(provider: "xai", type: "xai", home: home)
        case "kiro": return [kiroCLI(home)] + ConfiguredAccountImporter.kiroIDETokenRelativePaths.map { kiroIDE(home.appendingPathComponent($0)) }
        case "cursor":
            let instances = home == FileManager.default.homeDirectoryForCurrentUser
                ? AppInstanceManager.load().filter { $0.serviceType == .cursor && !$0.userDataDir.isEmpty } : []
            return [cursor(home.appendingPathComponent(CursorState.path))] + instances.map {
                cursor(URL(fileURLWithPath: $0.userDataDir).appendingPathComponent("User/globalStorage/state.vscdb"))
            }
        default: return []
        }
    }

    /// Take a tool's newer copy of this account's login. True when `file` changed.
    @discardableResult
    static func pull(onto file: URL, kind: String, copies: [Copy],
                     identify: ([String: Any]) async -> [String: Any] = ToolLoginSync.identify) async -> Bool {
        var changed = false
        for copy in copies {
            guard let stored = NativeUsageFetcher.readAuthPayload(at: file),
                  var native = copy.read(),
                  let theirs = TokenRefreshService.refreshToken(from: native),
                  theirs != TokenRefreshService.refreshToken(from: stored),
                  !AccountRenewal.isConsumed(kind: kind, token: theirs),
                  let expiry = TokenRefreshService.accessTokenExpiry(from: native), expiry > Date(),
                  expiry > TokenRefreshService.accessTokenExpiry(from: stored) ?? .distantPast else { continue }
            if kind == "kiro", KiroAccountIdentity.key(native) == nil { native = await identify(native) }
            guard isSameAccount(stored, native, kind: kind) else { continue }
            // Every tool spells the end date differently.
            native["expired"] = ISO8601DateFormatter().string(from: expiry)
            native["expires_at"] = native["expired"]
            var updated = TokenRefreshService.mergeTokens(from: TokenRefreshService.flattenedAuth(native), onto: stored)
            updated["last_refresh"] = ISO8601DateFormatter().string(from: Date())
            if AccountFile.replace(stored, with: updated, at: file) {
                NSLog("[ToolLoginSync] Took the newer login from %@ for %@", copy.name, file.lastPathComponent)
                changed = true
            }
        }
        return changed
    }

    /// Give every tool that held the exchanged token its replacement. A tool still on an older,
    /// already used token gets it too; it could only end the login.
    static func push(kind: String, oldRefresh: String, updated: [String: Any], copies: [Copy]) {
        for copy in copies {
            guard let native = copy.read(), let theirs = TokenRefreshService.refreshToken(from: native),
                  theirs == oldRefresh || AccountRenewal.isConsumed(kind: kind, token: theirs),
                  theirs == oldRefresh ? TokenRefreshService.canCopyTokens(from: updated, onto: native)
                      : isSameAccount(updated, native, kind: kind),
                  copy.write(updated, theirs) else { continue }
            NSLog("[ToolLoginSync] Gave %@ the renewed login", copy.name)
        }
    }

    private static func isSameAccount(_ ours: [String: Any], _ theirs: [String: Any], kind: String) -> Bool {
        switch kind {
        case "codex": return TokenRefreshService.sameCodexSeat(ours, as: theirs)
        case "kiro": return KiroAccountIdentity.sameAccount(ours, theirs)
        default: return AccountCredentialIdentity.sameAccount(ours, theirs)
        }
    }

    // MARK: - Kiro names nobody in its token files

    private static let lock = NSLock()
    private static var kiroOwners: [String: [String: Any]] = [:]

    static func identify(_ native: [String: Any]) async -> [String: Any] {
        guard let access = AccountCredentialIdentity.access(native) else { return native }
        let id = AccountCredentialIdentity.digest(access)
        func remembered() -> [String: Any]? { lock.lock(); defer { lock.unlock() }; return kiroOwners[id] }
        func remember(_ owner: [String: Any]) {
            lock.lock(); defer { lock.unlock() }
            if kiroOwners.count > 32 { kiroOwners.removeAll() }
            kiroOwners[id] = owner
        }
        if let known = remembered() { return native.merging(known) { _, verified in verified } }
        let owner = await NativeUsageFetcher.kiroAccountMetadata(payload: native)
        if !owner.isEmpty { remember(owner) }
        return native.merging(owner) { _, verified in verified }
    }

    // MARK: - The tools

    static func openCodeAuthURLs(home: URL) -> [URL] {
        let configured = home == FileManager.default.homeDirectoryForCurrentUser
            ? ProcessInfo.processInfo.environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("opencode/auth.json") } : nil
        let standard = [".local/share/opencode", ".config/opencode", ".opencode"].map { home.appendingPathComponent($0 + "/auth.json") }
        return ([configured].compactMap { $0 } + standard).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private static func openCode(provider: String, type: String, home: URL) -> [Copy] {
        openCodeAuthURLs(home: home).map { url in
            Copy(name: "OpenCode") {
                guard let entry = NativeUsageFetcher.readAuthPayload(at: url)?[provider] as? [String: Any],
                      entry["type"] as? String != "api",
                      let access = AccountCredentialIdentity.value(entry, ["access", "access_token"]) else { return nil }
                var payload: [String: Any] = ["type": type, "access_token": access]
                payload["refresh_token"] = AccountCredentialIdentity.value(entry, ["refresh", "refresh_token"])
                payload["account_id"] = type == "codex" ? AccountCredentialIdentity.value(entry, ["accountId", "account_id"]) : nil
                payload["email"] = AccountCredentialIdentity.email(["access_token": access, "email": entry["email"] as? String ?? ""])
                payload["expires_at"] = entry["expires"] ?? entry["expires_at"]
                return payload
            } write: { renewed, replacing in
                guard var root = try? PrivateFile.readJSON(at: url), var entry = root[provider] as? [String: Any],
                      AccountCredentialIdentity.value(entry, ["refresh", "refresh_token"]) == replacing else { return false }
                entry[entry["access_token"] == nil ? "access" : "access_token"] = renewed["access_token"]
                entry[entry["refresh_token"] == nil ? "refresh" : "refresh_token"] = renewed["refresh_token"]
                if let expiry = TokenRefreshService.accessTokenExpiry(from: renewed) {
                    entry["expires"] = Int64(expiry.timeIntervalSince1970 * 1000)
                }
                root[provider] = entry
                return (try? PrivateFile.writeJSON(root, to: url)) != nil
            }
        }
    }

    private static func grok(_ url: URL) -> Copy {
        Copy(name: "Grok") {
            NativeUsageFetcher.readGrokAppPayload(at: url)
        } write: { renewed, replacing in
            guard let access = AccountCredentialIdentity.value(renewed, ["access_token", "key"]) else { return false }
            return NativeUsageFetcher.updateGrokAppPayload(
                at: url, oldRefresh: replacing, accessToken: access,
                refreshToken: AccountCredentialIdentity.value(renewed, ["refresh_token"]),
                expiresAt: AccountCredentialIdentity.value(renewed, ["expired", "expires_at", "expiresAt"]))
        }
    }

    private static func kiroCLI(_ home: URL) -> Copy {
        Copy(name: "Kiro CLI") {
            KiroCLISession.currentPayload(home: home)
        } write: { renewed, replacing in
            guard let native = KiroCLISession.currentPayload(home: home),
                  TokenRefreshService.refreshToken(from: native) == replacing else { return false }
            return (try? KiroCLISession.apply(native.merging(renewed) { _, fresh in fresh }, home: home)) != nil
        }
    }

    private static func kiroIDE(_ url: URL) -> Copy {
        Copy(name: "Kiro") {
            guard var payload = NativeUsageFetcher.readAuthPayload(at: url), AccountCredentialIdentity.access(payload) != nil else { return nil }
            payload["type"] = "kiro"
            return payload
        } write: { renewed, replacing in
            guard var root = try? PrivateFile.readJSON(at: url), TokenRefreshService.refreshToken(from: root) == replacing,
                  let expiry = TokenRefreshService.accessTokenExpiry(from: renewed) else { return false }
            let camel = root["access_token"] == nil
            root[camel ? "accessToken" : "access_token"] = renewed["access_token"]
            root[camel ? "refreshToken" : "refresh_token"] = renewed["refresh_token"]
            root[camel ? "expiresAt" : "expires_at"] = ISO8601DateFormatter().string(from: expiry)
            return (try? PrivateFile.writeJSON(root, to: url)) != nil
        }
    }

    private static func cursor(_ database: URL) -> Copy {
        Copy(name: "Cursor") {
            CursorState.read(database)
        } write: { renewed, replacing in
            guard let access = AccountCredentialIdentity.value(renewed, ["access_token", "accessToken"]),
                  CursorState.read(database)?["refresh_token"] as? String == replacing else { return false }
            var values: [String: String?] = ["cursorAuth/accessToken": access, "cursor.accessToken": access]
            if let refresh = AccountCredentialIdentity.value(renewed, ["refresh_token", "refreshToken"]) {
                values["cursorAuth/refreshToken"] = refresh
            }
            return (try? VscdbStore.writeStrings(dbURL: database, values)) != nil
        }
    }
}

/// The login rows in Cursor's state database.
enum CursorState {
    static let path = "Library/Application Support/Cursor/User/globalStorage/state.vscdb"

    static func read(_ database: URL) -> [String: Any]? {
        guard let access = VscdbStore.readString(dbURL: database, key: "cursorAuth/accessToken") else { return nil }
        var payload: [String: Any] = ["type": "cursor", "access_token": access]
        payload["refresh_token"] = VscdbStore.readString(dbURL: database, key: "cursorAuth/refreshToken")
        payload["email"] = VscdbStore.readString(dbURL: database, key: "cursorAuth/cachedEmail")
        return payload
    }

    /// Every row one account needs, with the previous account's plan and missing values removed.
    static func rows(for account: [String: Any]) -> [String: String?]? {
        func text(_ keys: String...) -> String? { AccountCredentialIdentity.value(account, keys) }
        guard let access = text("access_token", "accessToken") else { return nil }
        let email = text("email", "cachedEmail")
        return [
            "cursorAuth/accessToken": access, "cursor.accessToken": access,
            "cursorAuth/refreshToken": text("refresh_token", "refreshToken"),
            "cursorAuth/cachedEmail": email, "cursor.email": email,
            "cursorAuth/stripeMembershipType": text("membership_type", "plan_type"),
        ]
    }
}
