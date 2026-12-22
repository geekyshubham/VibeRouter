import Foundation

/// What is left to do once an account's files are gone: other copies of the login on this Mac,
/// and the login itself at the provider.
extension AuthAccountLifecycle {
    /// The sign-out request still under way, so a command-line caller can wait for it before it exits.
    private(set) static var lastRevocation: Task<Void, Never>?
    private static let orphanAge: TimeInterval = 30 * 24 * 3600

    /// Files of other apps that a switch changes, by provider.
    private static func switchedFiles(_ kind: String, home: URL) -> [URL] {
        let paths: [String]
        switch kind {
        case "codex": paths = [".codex/auth.json"]
        case "claude": paths = [".claude.json", ".claude/.claude.json", ".claude/.credentials.json"]
        case "gemini": paths = [".gemini/oauth_creds.json", ".gemini/google_accounts.json"]
        case "antigravity":
            return [AntigravityCLIToken.tokenFileURL(home: home)] + AntigravityACPToken.profiles(home: home).map(AntigravityACPToken.tokenURL)
        default: paths = []
        }
        return paths.map { home.appendingPathComponent($0) }
    }

    /// Remove every copy of a removed account's login that VibeRouter made.
    static func forgetCopies(of payloads: [[String: Any]], files: [URL], authDirectory: URL, home: URL?,
                             desktop: ClaudeDesktopSession = .live) {
        for file in files {
            try? FileManager.default.removeItem(at: LoginBackup.url(for: file))
            AccountHealth.clear(file.lastPathComponent)
        }
        for payload in payloads.map(TokenRefreshService.flattenedAuth) {
            guard let kind = (payload["type"] as? String)?.lowercased() else { continue }
            if let refresh = TokenRefreshService.refreshToken(from: payload) { AccountRenewal.saved(kind: kind, token: refresh) }
            guard let home else { continue }
            // Backups only matter while a switch runs. One that is still here was left by an older version.
            for file in switchedFiles(kind, home: home) { try? FileManager.default.removeItem(at: LoginBackup.url(for: file)) }
            if kind == "claude", let uuid = AccountCredentialIdentity.value(payload, [ClaudeAccountIdentity.accountKey]),
               !savedPayloads(in: authDirectory).contains(where: { $0[ClaudeAccountIdentity.accountKey] as? String == uuid }) {
                desktop.forget(accountUuid: uuid)
            }
        }
    }

    /// At launch: remove backups in VibeRouter's own folder whose account is gone and that are old
    /// enough that nobody is waiting to restore them.
    @discardableResult
    static func removeOrphanedBackups(in directory: URL? = nil, now: Date = Date()) -> [URL] {
        let directory = directory ?? defaultAuthDirectory()
        let accounts = savedPayloads(in: directory)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == LoginBackup.pathExtension }.filter { backup in
            guard !FileManager.default.fileExists(atPath: backup.deletingPathExtension().path),
                  let changed = (try? FileManager.default.attributesOfItem(atPath: backup.path)[.modificationDate]) as? Date,
                  now.timeIntervalSince(changed) > orphanAge,
                  let login = NativeUsageFetcher.readAuthPayload(at: backup),
                  !accounts.contains(where: { AccountCredentialIdentity.mayBeSameAccount($0, login)
                      || AccountCredentialIdentity.sameAccount($0, login) }) else { return false }
            NSLog("[AuthLifecycle] Removing old backup %@", backup.lastPathComponent)
            return (try? FileManager.default.removeItem(at: backup)) != nil
        }
    }

    // MARK: - Tools that still use the login

    /// The other places on this Mac that hold the account's login.
    static func holders(of payload: [String: Any], authDirectory: URL) -> [String] {
        let payload = TokenRefreshService.flattenedAuth(payload)
        guard let kind = (payload["type"] as? String)?.lowercased() else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser
        var holders = ToolLoginSync.copies(kind: kind).filter { copy in
            copy.read().map { AccountCredentialIdentity.mayBeSameAccount(payload, $0) || AccountCredentialIdentity.sameAccount(payload, $0) } ?? false
        }.map(\.name)
        switch kind {
        case "codex":
            if let native = NativeUsageFetcher.readCodexAppPayload(), TokenRefreshService.sameCodexSeat(payload, as: native) { holders.append("Codex") }
            if InstanceSessions.codexHomes().compactMap(InstanceSessions.codexPayload)
                .contains(where: { TokenRefreshService.sameCodexSeat(payload, as: $0) }) { holders.append("a Codex instance") }
        case "claude":
            if let native = NativeUsageFetcher.readClaudeAppPayload(), ClaudeAccountIdentity.mayHold(file: payload, native: native) { holders.append("Claude Code") }
            if InstanceSessions.claudeOwner(of: payload) != nil { holders.append("a Claude Code instance") }
        case "gemini", "antigravity":
            // Google ends every login the user gave this app, not one token, so any sign of it counts.
            let email = AccountCredentialIdentity.email(payload)
            if kind == "gemini" {
                let active = (try? PrivateFile.readJSON(at: home.appendingPathComponent(".gemini/google_accounts.json")))?["active"] as? String
                if active?.lowercased() == email { holders.append("Gemini CLI") }
            } else {
                if NativeSessionManager.antigravityEmail()?.lowercased() == email { holders.append("Antigravity") }
                if let agy = AntigravityCLIToken.currentSnapshot(), agy.email == nil || agy.email?.lowercased() == email { holders.append("the agy command") }
                if AntigravityACPToken.profiles().contains(where: { AntigravityACPToken.snapshot(at: $0) != nil }) { holders.append("T3 Code") }
            }
        default: break
        }
        if savedPayloads(in: authDirectory).contains(where: {
            AccountCredentialIdentity.provider($0) == AccountCredentialIdentity.provider(payload)
                && AccountCredentialIdentity.email($0) != nil && AccountCredentialIdentity.email($0) == AccountCredentialIdentity.email(payload)
        }) { holders.append("another saved account") }
        return holders.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// A sentence for the removal confirmation. Nil when no other tool uses this login.
    static func stillSignedInNote(for account: AuthAccount) -> String? {
        guard let payload = NativeUsageFetcher.readAuthPayload(at: account.filePath) else { return nil }
        let tools = holders(of: payload, authDirectory: account.filePath.deletingLastPathComponent())
            .filter { $0 != "another saved account" && $0 != "T3 Code" }
        guard !tools.isEmpty else { return nil }
        return "\(ListFormatter.localizedString(byJoining: tools)) will stay signed in to this account. Sign out there too if you want it off this Mac."
    }

    // MARK: - Ending the login at the provider

    /// Only providers that publish a sign-out endpoint. Anthropic, Kiro, Cursor and Kimi do not.
    static func revocationRequest(for payload: [String: Any]) -> URLRequest? {
        let payload = TokenRefreshService.flattenedAuth(payload)
        guard let token = TokenRefreshService.refreshToken(from: payload) else { return nil }
        let endpoint: String
        var form = ["token": token, "token_type_hint": "refresh_token"]
        switch (payload["type"] as? String)?.lowercased() {
        case "codex":
            endpoint = "https://auth.openai.com/api/accounts/oauth/revoke"
            form["client_id"] = TokenRefreshService.openAIClientID
        case "xai", "grok":
            endpoint = "https://auth.x.ai/oauth2/revoke"
            form["client_id"] = TokenRefreshService.xAIClientID(from: payload)
        case "gemini", "antigravity":
            endpoint = "https://oauth2.googleapis.com/revoke"
            form = ["token": token]
        default: return nil
        }
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
        return request
    }

    /// Runs after the files are gone, and leaves a login alone that another tool or account still uses.
    static func revoke(_ payloads: [[String: Any]], authDirectory: URL) {
        lastRevocation = Task.detached(priority: .utility) {
            var ended: Set<String> = []
            for payload in payloads {
                guard let token = TokenRefreshService.refreshToken(from: TokenRefreshService.flattenedAuth(payload)),
                      ended.insert(token).inserted, let request = revocationRequest(for: payload),
                      holders(of: payload, authDirectory: authDirectory).isEmpty else { continue }
                let status = ((try? await AppHTTP.session.data(for: request))?.1 as? HTTPURLResponse)?.statusCode ?? 0
                NSLog("[AuthLifecycle] Ended the removed login at the provider: %@", (200..<300).contains(status) ? "yes" : "no")
            }
        }
    }

    private static func savedPayloads(in directory: URL) -> [[String: Any]] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .compactMap(NativeUsageFetcher.readAuthPayload)
    }
}
