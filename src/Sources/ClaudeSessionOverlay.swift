import Foundation
import Security

/// Reading Claude Code's own session and keeping the matching saved account in step with it.
extension NativeUsageFetcher {
    /// Copy a fresher Claude CLI session from Keychain or ~/.claude/.credentials.json onto the cli-proxy file.
    @discardableResult
    static func overlayClaudeCLICredentialsIfFresher(
        onto authFile: URL,
        localClaude: [String: Any]? = nil,
        now: Date = Date(),
        sessionAbsent: () -> Bool = NativeUsageFetcher.claudeSessionIsAbsent,
        claudeCodeOwner: () -> [String: Any]? = { NativeUsageFetcher.claudeCodeAccount() },
        readNative: () -> [String: Any]? = { NativeUsageFetcher.readClaudeAppPayload() },
        instanceOwner: ([String: Any]) -> InstanceSessions.ClaudeOwnership? = { InstanceSessions.claudeOwner(of: $0) }
    ) -> Bool {
        guard let original = readAuthPayload(at: authFile) else { return false }
        var payload = TokenRefreshService.flattenedAuth(original)
        var changed = false

        // A Claude Code instance holds this login: it renews it, VibeRouter only
        // follows. The main Claude Code's rules below must not release it.
        if let owned = instanceOwner(payload) {
            if let session = owned.session, shouldAdoptClaudeCLITokens(local: session, file: payload, now: now) {
                payload = adoptClaudeAccessToken(from: session, onto: payload, now: now)
                changed = true
            }
            if TokenRefreshService.parkRefreshToken(
                owned.session.flatMap(TokenRefreshService.refreshToken(from:)), in: &payload
            ) { changed = true }
            return changed ? AccountFile.replace(original, with: payload, at: authFile) : false
        }

        let local = localClaude ?? readNative()

        if let local, shouldAdoptClaudeCLITokens(local: local, file: payload, now: now) {
            payload = adoptClaudeAccessToken(from: local, onto: payload, now: now)
            changed = true
        }

        // Claude Code owns the rotating refresh token for this account. Leaving
        // it in ~/.cli-proxy-api lets the bundled proxy POST it, Anthropic
        // invalidates the previous RT, and `claude` logs out on the next request.
        // Park the native token instead of dropping it: once Claude Code signs
        // into another account, nothing else holds this account's session.
        if let local, text(local, ["access_token", "refresh_token"]) != nil {
            if ClaudeAccountIdentity.isSameLogin(file: payload, native: local) {
                if TokenRefreshService.parkRefreshToken(
                    TokenRefreshService.refreshToken(from: local), in: &payload
                ) { changed = true }
            } else if text(local, ["access_token"]) != nil,
                      AccountCredentialIdentity.hasConflict(payload, local),
                      TokenRefreshService.restoreParkedRefreshToken(in: &payload)
            {
                // Only a native session positively identified as someone else
                // releases the family; an unreadable Keychain proves nothing.
                NSLog("[ClaudeOverlay] Claude Code moved to another account; VibeRouter now renews %@",
                      authFile.lastPathComponent)
                changed = true
            }
        } else if payload[TokenRefreshService.parkedRefreshTokenKey] != nil,
                  sessionAbsent(),
                  TokenRefreshService.restoreParkedRefreshToken(in: &payload)
        {
            NSLog("[ClaudeOverlay] Claude Code has no session; VibeRouter now renews %@",
                  authFile.lastPathComponent)
            changed = true
        } else if local == nil, let owner = claudeCodeOwner() {
            // The Keychain is unreadable (VibeRouter's ad-hoc signature changes with
            // every build), but ~/.claude.json still names Claude Code's account.
            // Without this, a parked account was never handed back and expired, and
            // the active account's file kept a refresh token the proxy could POST.
            if AccountCredentialIdentity.mayBeSameAccount(payload, owner) {
                if TokenRefreshService.parkRefreshToken(nil, in: &payload) { changed = true }
            } else if AccountCredentialIdentity.hasConflict(payload, owner),
                      TokenRefreshService.restoreParkedRefreshToken(in: &payload) {
                NSLog("[ClaudeOverlay] Claude Code is signed into another account; VibeRouter now renews %@",
                      authFile.lastPathComponent)
                changed = true
            }
        }
        return changed ? AccountFile.replace(original, with: payload, at: authFile) : false
    }

    private static func adoptClaudeAccessToken(from local: [String: Any], onto file: [String: Any], now: Date) -> [String: Any] {
        var payload = file
        payload["access_token"] = text(local, ["access_token"]) ?? payload["access_token"]
        ClaudeAccountIdentity.adoptDetails(from: local, onto: &payload)
        if let exp = text(local, ["expired", "expires_at"]) {
            payload["expired"] = exp
            payload["expires_at"] = exp
        }
        payload["last_refresh"] = ISO8601DateFormatter().string(from: now)
        return payload
    }

    static func claudeSessionIsAbsent() -> Bool {
        let credentials = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
        let keychain = NativeKeychain.read(service: "Claude Code-credentials")
        return claudeSessionIsAbsent(
            keychain: keychain.data, status: keychain.status, file: try? Data(contentsOf: credentials)
        )
    }

    static func claudeSessionIsAbsent(keychain: Data?, status: OSStatus, file: Data?) -> Bool {
        switch status {
        case errSecItemNotFound:
            return claudeAppPayload(keychain: nil, file: file) == nil
        case errSecSuccess:
            guard let keychain,
                  let root = try? JSONSerialization.jsonObject(with: keychain) as? [String: Any] else { return false }
            // A login Claude Code could not renew stays there with empty tokens.
            guard let oauth = root["claudeAiOauth"], !(oauth is NSNull) else { return true }
            guard let session = oauth as? [String: Any] else { return false }
            return text(session, ["accessToken"]) == nil && text(session, ["refreshToken"]) == nil
        default:
            return false
        }
    }

    /// Run the Claude overlay on every Claude auth file, parking or releasing native refresh tokens.
    static func overlayClaudeCLICredentials(inDirectory directory: URL, localClaude: [String: Any]? = nil) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let local = localClaude ?? readClaudeAppPayload()
        for file in files where file.pathExtension == "json" {
            guard (readAuthPayload(at: file)?["type"] as? String)?.lowercased() == "claude" else { continue }
            _ = overlayClaudeCLICredentialsIfFresher(onto: file, localClaude: local)
        }
    }

    /// True when `local` is this file's login and has a newer or still valid access token.
    static func shouldAdoptClaudeCLITokens(
        local: [String: Any],
        file: [String: Any],
        now: Date = Date()
    ) -> Bool {
        let localFlat = TokenRefreshService.flattenedAuth(local)
        let fileFlat = TokenRefreshService.flattenedAuth(file)
        guard let localToken = text(localFlat, ["access_token"]) else { return false }
        let fileToken = text(fileFlat, ["access_token"])
        // The proxy deliberately has no refresh token. That difference alone
        // is not a new session and must not rewrite the file on every check.
        if fileToken == localToken { return false }
        guard ClaudeAccountIdentity.isSameLogin(file: fileFlat, native: localFlat) else { return false }

        func expiry(_ payload: [String: Any]) -> Date? {
            TokenRefreshService.parseDateAny(payload["expired"]) ?? TokenRefreshService.parseDateAny(payload["expires_at"])
        }
        let localExp = expiry(localFlat) ?? .distantFuture
        let fileExp = expiry(fileFlat) ?? .distantPast
        return (fileExp <= now && localExp > now) || localExp > fileExp || fileToken == nil
    }

    static func readClaudeAppPayload(waitingUpTo wait: TimeInterval = 0.5, fresh: Bool = false) -> [String: Any]? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let keychain = NativeKeychain.read(service: "Claude Code-credentials", waitingUpTo: wait, fresh: fresh)
        // An inaccessible item leaves the live session unknown; only a missing
        // item permits falling back to a possibly stale plaintext account.
        guard keychain.status == errSecSuccess || keychain.status == errSecItemNotFound,
              let session = claudeAppPayload(
                  keychain: keychain.data,
                  file: try? Data(contentsOf: home.appendingPathComponent(".claude/.credentials.json")))
        else { return nil }
        return ClaudeAccountIdentity.named(session, by: claudeCodeAccount(home: home))
    }

    /// The account Claude Code is signed into, from `oauthAccount` in ~/.claude.json.
    /// Claude Code and the VibeRouter switch write it beside the Keychain session.
    /// Unlike the Keychain it never needs a password, so it still decides who owns a
    /// Claude refresh token when the Keychain cannot be read.
    static func claudeCodeAccount(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: Any]? {
        for path in [".claude.json", ".claude/.claude.json"] {
            guard let account = readAuthPayload(at: home.appendingPathComponent(path))?["oauthAccount"] as? [String: Any],
                  let email = text(account, ["emailAddress"]), email.contains("@") else { continue }
            var owner: [String: Any] = ["type": "claude", "email": email]
            owner[ClaudeAccountIdentity.accountKey] = text(account, ["accountUuid"])
            owner[ClaudeAccountIdentity.organizationKey] = text(account, ["organizationUuid"])
            owner[ClaudeAccountIdentity.oauthAccountKey] = account
            return owner
        }
        return nil
    }

    /// Claude Code on macOS reads only its Keychain item while one exists; the
    /// plaintext file is its fallback. A file left by an earlier account switch
    /// is not the live session, even when its access token expires later.
    static func claudeAppPayload(keychain: Data?, file: Data?) -> [String: Any]? {
        guard let data = keychain ?? file,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let accessToken = text(oauth, ["accessToken"])
        else { return nil }

        var payload: [String: Any] = ["type": "claude", "access_token": accessToken]
        payload["refresh_token"] = text(oauth, ["refreshToken"])
        payload["email"] = text(oauth, ["email"])
        payload["subscriptionType"] = text(oauth, ["subscriptionType"])
        payload["rate_limit_tier"] = text(oauth, ["rateLimitTier"])
        payload[ClaudeAccountIdentity.accountKey] = text(root, ["accountUuid"]) ?? text(oauth, ["accountUuid"])
        payload[ClaudeAccountIdentity.organizationKey] = text(root, ["organizationUuid"]) ?? text(oauth, ["organizationUuid"])
        let details = ClaudeCodeStore.sessionDetails(of: oauth)
        if !details.isEmpty { payload[ClaudeAccountIdentity.sessionKey] = details }
        if let expiresAt = (oauth["expiresAt"] as? NSNumber)?.doubleValue {
            let exp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: expiresAt / 1000))
            payload["expired"] = exp
            payload["expires_at"] = exp
        }
        return payload
    }

    private static func text(_ payload: [String: Any], _ keys: [String]) -> String? {
        AccountCredentialIdentity.value(payload, keys)
    }
}
