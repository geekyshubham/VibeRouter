import AppKit
import Foundation

/// Proactively refreshes OAuth access tokens before they expire.
/// Access tokens are short-lived; refresh tokens keep sessions alive.
enum TokenRefreshService {
    /// Refresh when the access token expires within this grace window.
    static let graceInterval: TimeInterval = 15 * 60 // 15 minutes
    /// How often the background timer checks auth files.
    static let pollInterval: TimeInterval = 3 * 60 // 3 minutes
    /// Codex access tokens last ~10 days; OpenAI refresh tokens die around ~30 days if never rotated.
    /// Rotate unused sessions well before that wall so idle accounts stay valid.
    static let unusedSessionRefreshAge: TimeInterval = 7 * 24 * 60 * 60

    static let openAIClientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    /// Must match the original authorize grant. Refreshing without `offline_access`
    /// can yield tokens that cannot be refreshed again after ~30 days.
    static let openAIRefreshScope = "openid email profile offline_access"
    static let anthropicClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private static let googleClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    private static let googleClientSecret = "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"
    static let kimiClientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
    /// The Gemini CLI's public client, for logins made by it or by the bundled Gemini sign-in.
    static let geminiCLIClient = AntigravityACPToken.OAuthClient(
        id: "681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com",
        secret: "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")
    /// The agy ACP server refreshes stored logins with the client that minted them.
    static let antigravityACPClient = AntigravityACPToken.OAuthClient(id: googleClientID, secret: googleClientSecret)
    /// Public Cursor desktop OAuth client (same one Cockpit Tools uses).
    static let cursorClientID = "KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB"

    private static var timer: Timer?
    private static var wakeObserver: NSObjectProtocol?
    /// Providers whose logins VibeRouter renews.
    static let renewableKinds: Set<String> = ["codex", "claude", "antigravity", "gemini", "xai", "grok", "kiro", "kimi", "cursor"]
    static var liveAuthDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cli-proxy-api")
    }
    private static let isoFormatters: [ISO8601DateFormatter] = {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return [fractional, standard]
    }()

    @discardableResult
    static func startAutoRefresh() -> Timer {
        stopAutoRefresh()
        let timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { _ in
            Task { await refreshAllNearExpiry() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Timers do not fire while the Mac sleeps, and tokens expire meanwhile.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in Task { await refreshAllNearExpiry() } }
        Task {
            AuthAccountLifecycle.removeOrphanedBackups()
            await refreshAllNearExpiry()
        }
        return timer
    }

    static func stopAutoRefresh() {
        timer?.invalidate()
        timer = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    /// Refresh every refreshable auth file whose access token is within the grace period (or already past).
    /// Paused accounts are included: a paused login that is never renewed is lost.
    @discardableResult
    static func refreshAllNearExpiry(force: Bool = false) async -> Int {
        let directory = liveAuthDirectory
        await ClaudeAccountIdentity.identifyFiles(in: directory, native: NativeUsageFetcher.readClaudeAppPayload())
        let refreshed = await refreshAll(in: directory, force: force)
        pushAntigravityTokensToCLIIfFresher(authDirectory: directory)
        pushAntigravityTokensToACPIfFresher(authDirectory: directory)
        if refreshed > 0 { await announceChange() }
        return refreshed
    }

    /// Files that share a refresh token are renewed once and all receive the new one, or the
    /// leftover file's next refresh sends `refresh_token_reused` and OpenAI revokes the whole family.
    static func refreshAll(in directory: URL, force: Bool = false,
                           send: @escaping GrantSender = { await sendGrant(kind: $0, payload: $1) }) async -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let jobs = files.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { file -> AuthRefreshJob? in
            guard let payload = NativeUsageFetcher.readAuthPayload(at: file).map(flattenedAuth),
                  let kind = (payload["type"] as? String)?.lowercased(), renewableKinds.contains(kind) else { return nil }
            return AuthRefreshJob(file: file, payload: payload, type: kind, refresh: refreshToken(from: payload))
        }
        var refreshed = 0
        for job in groupedByRefreshToken(jobs).compactMap(\.first) {
            if case .renewed = await renew(job.file, force: force, send: send) { refreshed += 1 }
        }
        return refreshed
    }

    /// True when the account has a working login afterwards.
    static func refreshAccountFile(_ file: URL, force: Bool = false) async -> Bool {
        switch await renew(file, force: force) {
        case .renewed:
            if isLive(file), (NativeUsageFetcher.readAuthPayload(at: file)?["type"] as? String)?.lowercased() == "antigravity" {
                pushAntigravityTokensToCLIIfFresher(authDirectory: liveAuthDirectory)
                pushAntigravityTokensToACPIfFresher(authDirectory: liveAuthDirectory)
            }
            await announceChange()
            return true
        case .stillValid: return true
        case .refused, .failed: return false
        }
    }

    private static func announceChange() async {
        await MainActor.run { NotificationCenter.default.post(name: .authDirectoryChanged, object: nil) }
    }

    // MARK: - Renewing one account

    enum RenewalOutcome: Equatable {
        case renewed, stillValid, refused, failed
    }

    /// Other tools' logins are only involved for VibeRouter's real accounts, never for a test folder.
    private static func isLive(_ file: URL) -> Bool {
        file.deletingLastPathComponent().standardizedFileURL == liveAuthDirectory.standardizedFileURL
    }

    /// Two organisations on one address share a lock, which costs nothing and survives a login
    /// learning its user ID halfway through.
    static func lockKey(kind: String, payload: [String: Any]) -> String {
        kind + ":" + (AccountCredentialIdentity.email(payload) ?? AccountCredentialIdentity.key(payload))
    }

    /// The only place that exchanges a saved account's refresh token.
    static func renew(_ file: URL, force: Bool = false,
                      send: @escaping GrantSender = { await sendGrant(kind: $0, payload: $1) }) async -> RenewalOutcome {
        guard let seen = NativeUsageFetcher.readAuthPayload(at: file).map(flattenedAuth),
              let kind = (seen["type"] as? String)?.lowercased(), renewableKinds.contains(kind) else { return .failed }
        let live = isLive(file)
        if live, kind == "claude" {
            _ = await refreshNativeClaudeSessionIfNeeded(account: seen, force: force)
        }
        let outcome = await AccountRenewal.withLock(lockKey(kind: kind, payload: seen)) {
            await renewLocked(file, kind: kind, seen: seen, force: force, live: live, send: send)
        }
        if outcome == nil { NSLog("[TokenRefresh] %@ is being renewed by another process", file.lastPathComponent) }
        return outcome ?? .failed
    }

    private static func renewLocked(_ file: URL, kind: String, seen: [String: Any], force: Bool, live: Bool,
                                    send: @escaping GrantSender) async -> RenewalOutcome {
        let copies = live ? ToolLoginSync.copies(kind: kind) : []
        if live {
            // Adopt a newer session from the tool that shares this login before considering a
            // network refresh. Posting a leftover token ends the login for both.
            switch kind {
            case "codex": _ = NativeUsageFetcher.overlayCodexCLICredentialsIfFresher(onto: file)
            case "claude": _ = NativeUsageFetcher.overlayClaudeCLICredentialsIfFresher(onto: file)
            default: break
            }
            // What a tool renewed has to reach the server before the server uses the old token.
            if force || shouldRefresh(payload: seen) || RemoteServer.shared.route != nil { await ToolLoginSync.pull(onto: file, kind: kind, copies: copies) }
        }
        guard let payload = NativeUsageFetcher.readAuthPayload(at: file).map(flattenedAuth) else { return .failed }
        let isUsable = (accessTokenExpiry(from: payload) ?? .distantFuture) > Date()
        let id = file.lastPathComponent
        let held = refreshToken(from: payload) ?? AccountCredentialIdentity.value(payload, [parkedRefreshTokenKey])
        if let held, let reason = AccountHealth.needsSignInReason(id), Refusal(rawValue: reason) != nil,
           !AccountRenewal.isConsumed(kind: kind, token: held) {
            // The refused login was replaced since, by a sign-in or by the tool that shares it.
            AccountHealth.clear(id)
        }
        guard let refresh = refreshToken(from: payload) else { return isUsable ? .stillValid : .failed }
        // Whoever held the lock before may have done this already.
        let renewedMeanwhile = refresh != refreshToken(from: seen) && isUsable
        guard shouldRefresh(payload: payload) || (force && !renewedMeanwhile) else {
            if live, kind == "codex" { _ = pushCodexTokensToCLIIfFresher(payload) }
            return .stillValid
        }
        if live, kind == "claude", claudeCodeHolds(payload) { return isUsable ? .stillValid : .failed }
        if live, RemoteServer.shared.renews(id, kind: kind, isUsable: isUsable) {
            // Two computers renewing one login end it. The server's renewal arrives with the next sync.
            Task { await AccountSyncRunner.shared.run() }
            return isUsable ? .stillValid : .failed
        }
        guard AccountCredentialIdentity.isConsistent(payload) else { return .failed }

        switch await grant(kind: kind, payload: payload, send: send) {
        case .failed:
            return .failed
        case .reuseRevoked:
            markSignedOut(kind: kind, refresh: refresh, refusal: .signedOut, in: file.deletingLastPathComponent())
            return .refused
        case .refused(let refusal):
            markSignedOut(kind: kind, refresh: refresh, refusal: refusal, in: file.deletingLastPathComponent())
            return .refused
        case .success(let json):
            guard var updated = applyGrant(json, kind: kind, to: payload) else { return .failed }
            if kind == "kiro", KiroAWSAuth.isAWSSession(updated) { updated = await KiroAWSAuth.withProfileArn(updated) }
            guard store(updated, kind: kind, replacing: refresh, in: file) else { return .failed }
            AccountRenewal.saved(kind: kind, token: refresh)
            AccountHealth.clear(id)
            spread(updated, kind: kind, replacing: refresh, from: file, live: live, copies: copies)
            NSLog("[TokenRefresh] Refreshed %@", id)
            return .renewed
        }
    }

    /// Gives the renewed login to every other file and tool that still holds the old one.
    private static func spread(_ updated: [String: Any], kind: String, replacing refresh: String, from file: URL, live: Bool,
                               copies: [ToolLoginSync.Copy]) {
        _ = propagateRotatedTokens(oldRefresh: refresh, updated: updated,
                                   authDirectory: live ? nil : file.deletingLastPathComponent(), skipping: [file.path])
        guard live else { return }
        syncNativeCredentialStores(type: kind, oldRefresh: refresh, updated: updated)
        ToolLoginSync.push(kind: kind, oldRefresh: refresh, updated: updated, copies: copies)
    }

    /// The server renewed the login of `file`. The tools on this Mac that share it need the new one too.
    static func handOn(_ file: URL, before: [String: Any], after: [String: Any]) async {
        let updated = flattenedAuth(after)
        guard let kind = (updated["type"] as? String)?.lowercased(), let old = refreshToken(from: before), refreshToken(from: updated) != nil else { return }
        if old != refreshToken(from: updated) { AccountRenewal.consume(kind: kind, token: old) }
        spread(updated, kind: kind, replacing: old, from: file, live: isLive(file), copies: ToolLoginSync.copies(kind: kind))
        if kind == "antigravity" {
            pushAntigravityTokensToCLIIfFresher(authDirectory: liveAuthDirectory)
            pushAntigravityTokensToACPIfFresher(authDirectory: liveAuthDirectory)
        }
    }

    /// Put renewed tokens into the account's file as it is now. False keeps them in `AccountRenewal`
    /// for the next attempt, because the provider has already dropped the old ones.
    private static func store(_ updated: [String: Any], kind: String, replacing refresh: String, in file: URL) -> Bool {
        let directory = file.deletingLastPathComponent()
        enum Result { case written, removed, otherAccount, failed }
        let result: Result = AccountCredentialStore.locked(directory) {
            guard FileManager.default.fileExists(atPath: file.path) else { return .removed }
            guard let current = NativeUsageFetcher.readAuthPayload(at: file) else { return .failed }
            // A new sign-in landed while the request ran; it is newer than this answer.
            if let now = refreshToken(from: current), now != refresh { return .removed }
            guard canCopyTokens(from: updated, onto: current) else { return .otherAccount }
            return AccountFile.write(mergeTokens(from: updated, onto: current), to: file) ? .written : .failed
        } ?? .failed
        switch result {
        case .written: return true
        case .failed: return false
        case .removed:
            AccountRenewal.saved(kind: kind, token: refresh)
            return false
        case .otherAccount:
            // The provider says this login is someone else's. Keep it under its own name.
            var record = updated
            for key in ["viberouter_account_key", ClaudeAccountIdentity.oauthAccountKey] { record[key] = nil }
            if (try? AccountCredentialStore.save(record, in: directory)) != nil { AccountRenewal.saved(kind: kind, token: refresh) }
            AccountHealth.markNeedsSignIn(file.lastPathComponent,
                                          reason: "The saved login belongs to a different account. Sign in to this account again.")
            return false
        }
    }

    /// Every copy of the refused login needs a new sign-in, not only the file that was renewed.
    private static func markSignedOut(kind: String, refresh: String, refusal: Refusal, in directory: URL) {
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension == "json" {
            guard let payload = NativeUsageFetcher.readAuthPayload(at: file),
                  (payload["type"] as? String)?.lowercased() == kind, refreshToken(from: payload) == refresh else { continue }
            // The first answer says why; later checks only know that the login is used up.
            if AccountHealth.needsSignInReason(file.lastPathComponent) == nil {
                AccountHealth.markNeedsSignIn(file.lastPathComponent, reason: refusal.reason)
            }
        }
    }

    static func claudeCodeRenews(_ payload: [String: Any]) -> Bool {
        let payload = flattenedAuth(payload)
        guard (payload["type"] as? String)?.lowercased() == "claude" else { return false }
        return AccountCredentialIdentity.value(payload, [parkedRefreshTokenKey]) != nil && refreshToken(from: payload) == nil
            || InstanceSessions.claudeOwner(of: payload) != nil
            || !shouldNetworkRefreshClaude(payload: payload, native: NativeUsageFetcher.readClaudeAppPayload())
    }

    private static func claudeCodeHolds(_ payload: [String: Any]) -> Bool {
        let held = InstanceSessions.claudeOwner(of: payload) != nil
            || !shouldNetworkRefreshClaude(payload: payload, native: NativeUsageFetcher.readClaudeAppPayload())
        if held { NSLog("[TokenRefresh] Skipping Anthropic refresh; Claude Code owns this login") }
        return held
    }

    // MARK: - Decision

    @discardableResult
    static func refreshNativeClaudeSessionIfNeeded(account: [String: Any], force: Bool = false) async -> Bool {
        if let owned = InstanceSessions.claudeOwner(of: account) {
            // Keep an idle instance's login alive the same way: its own Claude
            // Code renews it, inside the instance's config dir.
            guard ClaudeNativeSessionRefresh.shouldRefresh(account: account, native: owned.session, force: force)
            else { return false }
            let configDir = owned.home.configDir
            _ = await ClaudeNativeSessionRefresh.runner(for: configDir.path).run {
                await Task.detached(priority: .utility) {
                    ClaudeNativeSessionRefresh.requestNativeRefresh(configDir: configDir)
                }.value
            }
            guard case .signedIn(let native) = InstanceSessions.claudeSession(home: owned.home, fresh: true),
                  ClaudeAccountIdentity.isSameLogin(file: account, native: native),
                  let expiry = accessTokenExpiry(from: native), expiry > Date() else { return false }
            return true
        }
        let before = NativeUsageFetcher.readClaudeAppPayload()
        guard ClaudeNativeSessionRefresh.shouldRefresh(
            account: account, native: before, force: force
        ) else { return false }
        let completed = await ClaudeNativeSessionRefresh.shared.run {
            await Task.detached(priority: .utility) {
                ClaudeNativeSessionRefresh.requestNativeRefresh()
            }.value
        }
        let native = NativeUsageFetcher.readClaudeAppPayload()
        ClaudeNativeSessionRefresh.recordOutcome(
            completed: completed, before: before, after: native
        )
        guard let native,
              ClaudeAccountIdentity.mayHold(file: account, native: native),
              let expiry = accessTokenExpiry(from: native), expiry > Date() else { return false }
        return true
    }

    /// True when the access token is near/past expiry, or when a Codex-style session is old
    /// enough that its refresh token would otherwise hit OpenAI's idle-expiry wall.
    static func shouldRefresh(payload: [String: Any]) -> Bool {
        let payload = flattenedAuth(payload)
        guard refreshToken(from: payload) != nil else { return false }

        let now = Date()
        let deadline = now.addingTimeInterval(graceInterval)

        if let exp = accessTokenExpiry(from: payload) {
            if exp <= deadline { return true }
            if let iat = accessTokenIssuedAt(from: payload),
               iat.addingTimeInterval(unusedSessionRefreshAge) <= now
            {
                return true
            }
            return false
        }

        // No parseable expiry — refresh opportunistically if last_refresh is old.
        if let last = parseDateAny(payload["last_refresh"])
            ?? parseDateAny(payload["expired"])
        {
            return last.addingTimeInterval(30 * 60) <= now
        }
        return true
    }

    struct AuthRefreshJob {
        let file: URL
        let payload: [String: Any]
        let type: String
        let refresh: String?
    }

    /// One group per (provider, refresh_token). Files without a refresh token stay unique.
    static func groupedByRefreshToken(_ jobs: [AuthRefreshJob]) -> [[AuthRefreshJob]] {
        var groups: [String: [AuthRefreshJob]] = [:]
        var order: [String] = []
        for job in jobs {
            let key: String
            if let rt = job.refresh, !rt.isEmpty {
                key = job.type + "\u{1e}" + rt
            } else {
                key = job.type + "\u{1e}file\u{1e}" + job.file.path
            }
            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(job)
        }
        return order.compactMap { groups[$0] }
    }

    /// Copy rotated tokens onto every auth file that still holds `oldRefresh`,
    /// plus same-seat siblings (email + chatgpt_account_id) even if their RT is already stale.
    /// Cockpit copies live under `tokens` and used to keep a dead RT that switch then sent first.
    @discardableResult
    static func propagateRotatedTokens(
        oldRefresh: String,
        updated: [String: Any],
        authDirectory: URL? = nil,
        skipping skipped: Set<String> = []
    ) -> Int {
        let trimmed = oldRefresh.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let authDir = authDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cli-proxy-api")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: authDir,
            includingPropertiesForKeys: nil
        ) else { return 0 }

        var wrote = 0
        for file in files where file.pathExtension == "json" {
            if skipped.contains(file.path) { continue }
            guard let payload = NativeUsageFetcher.readAuthPayload(at: file) else { continue }
            guard canCopyTokens(from: updated, onto: payload) else { continue }
            let matchesRefresh = refreshToken(from: payload) == trimmed
            let matchesSeat = (updated["type"] as? String)?.lowercased() == "codex"
                && sameCodexSeat(payload, as: updated)
            guard matchesRefresh || matchesSeat else { continue }
            // Matching lineages receive rotated tokens only after identity checks.
            // Seat fan-out must also preserve a fresher copy.
            if !matchesRefresh {
                if seatsConflict(payload, updated: updated) { continue }
                if hasNewerAccessToken(payload, than: updated) { continue }
            }
            if AccountFile.replace(payload, with: mergeTokens(from: updated, onto: payload), at: file) {
                AccountHealth.clear(file.lastPathComponent)
                wrote += 1
                NSLog("[TokenRefresh] Synced rotated refresh token to %@", file.lastPathComponent)
            }
        }
        // Native/Cockpit copies only when operating on the real auth dir — tests pass a temp path.
        if authDirectory == nil {
            if syncCodexAuthJSON(oldRefresh: trimmed, updated: updated) {
                wrote += 1
            }
            wrote += syncCockpitCodexAccounts(oldRefresh: trimmed, updated: updated)
        }
        return wrote
    }

    /// `agy` can't renew a token minted for VibeRouter's OAuth client, so VibeRouter renews it and
    /// hands the newest access token to `agy` for the account it is signed into.
    @discardableResult
    static func pushAntigravityTokensToCLIIfFresher(authDirectory: URL) -> Bool {
        guard let cli = AntigravityCLIToken.currentSnapshot(),
              let cliRefresh = cli.refreshToken,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: authDirectory,
                  includingPropertiesForKeys: nil
              )
        else { return false }

        for file in files where file.pathExtension == "json" {
            guard let raw = NativeUsageFetcher.readAuthPayload(at: file),
                  (raw["type"] as? String)?.lowercased() == "antigravity"
            else { continue }
            let payload = flattenedAuth(raw)
            guard refreshToken(from: payload) == cliRefresh else { continue }

            var access = cli.accessToken
            var expiry = cli.expiry
            if let fresh = stringValue(payload, keys: ["access_token"]),
               fresh != cli.accessToken,
               let freshExpiry = accessTokenExpiry(from: payload),
               freshExpiry > Date(),
               freshExpiry > (cli.expiry ?? .distantPast)
            {
                access = fresh
                expiry = freshExpiry
            }
            // agy believes its stored email over the token. A switch made before that field was
            // written leaves agy announcing the previous account, so put the token's owner back.
            let owner = stringValue(payload, keys: ["email"])
            let emailIsStale = owner.map { $0.caseInsensitiveCompare(cli.email ?? "") != .orderedSame } ?? false
            guard access != cli.accessToken || emailIsStale, let expiry else { return false }

            let result = AntigravityCLIToken.apply(
                accessToken: access,
                refreshToken: cliRefresh,
                idToken: stringValue(payload, keys: ["id_token"]) ?? cli.idToken,
                email: owner,
                expiry: expiry
            )
            if result == .updated {
                NSLog("[TokenRefresh] Handed Antigravity login to agy CLI (%@)", file.lastPathComponent)
            }
            return result == .updated
        }
        return false
    }

    /// Keep T3 Code's agy ACP profiles on VibeRouter's newest access token for the login they hold.
    /// A profile that was never signed in follows the account the agy CLI was switched to.
    @discardableResult
    static func pushAntigravityTokensToACPIfFresher(authDirectory: URL) -> Int {
        let profiles = AntigravityACPToken.profiles()
        guard !profiles.isEmpty,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: authDirectory,
                  includingPropertiesForKeys: nil
              )
        else { return 0 }
        let accounts = files
            .filter { $0.pathExtension == "json" }
            .compactMap { NativeUsageFetcher.readAuthPayload(at: $0) }
            .filter { ($0["type"] as? String)?.lowercased() == "antigravity" }
            .map(flattenedAuth)
        let activeRefresh = AntigravityCLIToken.currentSnapshot()?.refreshToken

        var wrote = 0
        for profile in profiles {
            let current = AntigravityACPToken.snapshot(at: profile)
            guard let target = current?.refreshToken ?? activeRefresh,
                  let account = accounts.first(where: { refreshToken(from: $0) == target }),
                  let access = stringValue(account, keys: ["access_token"]),
                  access != current?.accessToken,
                  let expiry = accessTokenExpiry(from: account),
                  expiry > Date(),
                  expiry > (current?.expiry ?? .distantPast)
            else { continue }
            if AntigravityACPToken.write(
                profile: profile,
                client: antigravityACPClient,
                accessToken: access,
                refreshToken: target,
                expiry: expiry
            ) {
                wrote += 1
                NSLog("[TokenRefresh] Handed Antigravity token to T3 Code ACP profile %@",
                      String(profile.deletingLastPathComponent().lastPathComponent.prefix(12)))
            }
        }
        return wrote
    }

    /// Official Codex CLI/desktop share the same rotating token via ~/.codex/auth.json + keychain.
    /// Leave that copy stale and the next CLI refresh sends refresh_token_reused.
    @discardableResult
    private static func syncCodexAuthJSON(oldRefresh: String, updated: [String: Any]) -> Bool {
        guard (updated["type"] as? String)?.lowercased() == "codex" else { return false }
        let main = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        var wrote = false
        // Codex instances keep their own copy of a seat; a stale one would send
        // refresh_token_reused just like a stale ~/.codex.
        for codexHome in [main] + InstanceSessions.codexHomes() {
            if syncCodexAuthJSON(oldRefresh: oldRefresh, updated: updated, codexHome: codexHome) { wrote = true }
        }
        return wrote
    }

    private static func syncCodexAuthJSON(oldRefresh: String, updated: [String: Any], codexHome: URL) -> Bool {
        let url = codexHome.appendingPathComponent("auth.json")
        // A damaged file is Codex's to repair; writing over it would drop whatever it still holds.
        guard let root = try? PrivateFile.readJSON(at: url), canCopyTokens(from: updated, onto: root) else { return false }
        let matchesRefresh = refreshToken(from: root) == oldRefresh
        guard matchesRefresh || sameCodexSeat(root, as: updated) else { return false }
        if !matchesRefresh, seatsConflict(root, updated: updated) || hasNewerAccessToken(root, than: updated) { return false }
        guard writeCodexCLITokens(from: updated, to: url, codexHome: codexHome) else { return false }
        NSLog("[TokenRefresh] Synced rotated refresh token to %@", url.path)
        return true
    }

    /// Nested Cockpit `~/.antigravity_cockpit/codex_accounts/*.json` share the rotating RT.
    @discardableResult
    private static func syncCockpitCodexAccounts(oldRefresh: String, updated: [String: Any]) -> Int {
        guard (updated["type"] as? String)?.lowercased() == "codex" else { return 0 }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".antigravity_cockpit/codex_accounts")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else { return 0 }

        var wrote = 0
        for file in files where file.pathExtension == "json" {
            guard var root = NativeUsageFetcher.readAuthPayload(at: file) else { continue }
            guard canCopyTokens(from: updated, onto: root) else { continue }
            var tokens = (root["tokens"] as? [String: Any]) ?? [:]
            let stored = stringValue(tokens, keys: ["refresh_token"])
                ?? stringValue(root, keys: ["refresh_token"])
            let matchesRefresh = stored == oldRefresh
            let matchesSeat = sameCodexSeat(root, as: updated)
            guard matchesRefresh || matchesSeat else { continue }
            if !matchesRefresh {
                if seatsConflict(root, updated: updated) { continue }
                if hasNewerAccessToken(root, than: updated) { continue }
            }
            if let access = stringValue(updated, keys: ["access_token"]) {
                tokens["access_token"] = access
                root["access_token"] = access
            }
            if let refresh = stringValue(updated, keys: ["refresh_token"]) {
                tokens["refresh_token"] = refresh
                root["refresh_token"] = refresh
            }
            if let idToken = stringValue(updated, keys: ["id_token"]) {
                tokens["id_token"] = idToken
                root["id_token"] = idToken
            }
            root["tokens"] = tokens
            root["token_updated_at"] = isoString(Date())
            if writeAuthFile(root, to: file) {
                wrote += 1
                NSLog("[TokenRefresh] Synced rotated refresh token to cockpit %@", file.lastPathComponent)
            }
        }
        return wrote
    }

    /// Same ChatGPT login + workspace. Team members share account_id — email must match too.
    static func sameCodexSeat(_ payload: [String: Any], as updated: [String: Any]) -> Bool {
        let a = flattenedAuth(payload)
        let b = flattenedAuth(updated)
        guard codexIdentityIsConsistent(a), codexIdentityIsConsistent(b) else { return false }
        guard canCopyTokens(from: b, onto: a) else { return false }
        guard let idA = seatAccountID(a), let idB = seatAccountID(b),
              idA.caseInsensitiveCompare(idB) == .orderedSame
        else { return false }
        guard let emailA = seatEmail(a), let emailB = seatEmail(b),
              emailA.caseInsensitiveCompare(emailB) == .orderedSame
        else { return false }
        return true
    }

    /// A shared refresh token is not permission to replace a different provider,
    /// ChatGPT member, or workspace's access token and identity.
    static func canCopyTokens(from updated: [String: Any], onto original: [String: Any]) -> Bool {
        let a = flattenedAuth(original)
        let b = flattenedAuth(updated)
        guard !AccountCredentialIdentity.hasConflict(a, b) else { return false }
        let typeA = stringValue(a, keys: ["type"])?.lowercased()
        let typeB = stringValue(b, keys: ["type"])?.lowercased()
        if let typeA, let typeB, typeA != typeB { return false }
        if typeA == "codex" || typeB == "codex" {
            guard codexIdentityIsConsistent(a), codexIdentityIsConsistent(b) else { return false }
            if let left = seatAccountID(a), let right = seatAccountID(b),
               left.caseInsensitiveCompare(right) != .orderedSame { return false }
            if let left = seatEmail(a), let right = seatEmail(b),
               left.caseInsensitiveCompare(right) != .orderedSame { return false }
            let userA = CodexWorkspaceCredentials.chatgptUserID(from: stringValue(a, keys: ["access_token"]))
            let userB = CodexWorkspaceCredentials.chatgptUserID(from: stringValue(b, keys: ["access_token"]))
            if let userA, let userB, userA != userB { return false }
        }
        if typeA == "kiro" || typeB == "kiro" {
            if let left = KiroAccountIdentity.key(a), let right = KiroAccountIdentity.key(b), left != right {
                return false
            }
        }
        return true
    }

    static func codexIdentityIsConsistent(_ json: [String: Any]) -> Bool {
        let json = flattenedAuth(json)
        let accessEmail = JWTEmailExtractor.email(from: stringValue(json, keys: ["access_token"]))
        let idEmail = JWTEmailExtractor.email(from: stringValue(json, keys: ["id_token"]))
        if let accessEmail, let idEmail, accessEmail.caseInsensitiveCompare(idEmail) != .orderedSame { return false }
        if let actual = accessEmail ?? idEmail, let stored = stringValue(json, keys: ["email"]), !stored.isEmpty {
            return actual.caseInsensitiveCompare(stored) == .orderedSame
        }
        return true
    }

    /// JWT seats disagree — do not copy Team tokens onto a Go file (or vice versa).
    private static func seatsConflict(_ payload: [String: Any], updated: [String: Any]) -> Bool {
        let a = flattenedAuth(payload)
        let b = flattenedAuth(updated)
        guard let idA = CodexWorkspaceCredentials.chatgptAccountID(from: stringValue(a, keys: ["access_token"])),
              let idB = CodexWorkspaceCredentials.chatgptAccountID(from: stringValue(b, keys: ["access_token"]))
        else { return false }
        return idA.caseInsensitiveCompare(idB) != .orderedSame
    }

    private static func hasNewerAccessToken(_ payload: [String: Any], than updated: [String: Any]) -> Bool {
        let a = flattenedAuth(payload)
        let b = flattenedAuth(updated)
        guard let oldExp = jwtExpiry(stringValue(a, keys: ["access_token"]) ?? ""),
              let newExp = jwtExpiry(stringValue(b, keys: ["access_token"]) ?? "")
        else { return false }
        return oldExp > newExp
    }

    static func flattenedAuth(_ json: [String: Any]) -> [String: Any] {
        var out = json
        // `tokens` is Codex's layout, `token` the one the bundled Gemini sign-in saves.
        for wrapper in ["tokens", "token"] {
            guard let nested = json[wrapper] as? [String: Any] else { continue }
            for (key, value) in nested where out[key] == nil { out[key] = value }
        }
        return out
    }

    private static func seatAccountID(_ json: [String: Any]) -> String? {
        CodexWorkspaceCredentials.chatgptAccountID(from: stringValue(json, keys: ["access_token"]))
            ?? stringValue(json, keys: ["account_id", "chatgpt_account_id"])
    }

    static func seatEmail(_ json: [String: Any]) -> String? {
        // The access token is the identity queried upstream. A stale label or
        // ID token must never authorize copying another Team member's tokens.
        JWTEmailExtractor.email(from: stringValue(json, keys: ["access_token"]))
            ?? JWTEmailExtractor.email(from: stringValue(json, keys: ["id_token"]))
            ?? stringValue(json, keys: ["email"])
    }

    /// Put renewed tokens where this file keeps them.
    static func mergeTokens(from updated: [String: Any], onto original: [String: Any]) -> [String: Any] {
        var out = original
        if var nested = original["token"] as? [String: Any] {
            // The bundled Gemini sign-in reads only this object, so a second copy beside it would go stale.
            for key in ["access_token", "refresh_token", "id_token", "expires_in"] where updated[key] != nil && (nested[key] != nil || key == "access_token") {
                nested[key] = updated[key]
            }
            nested["expiry"] = updated["expired"] ?? updated["expires_at"]
            out["token"] = nested
            for key in ["access_token", "refresh_token", "id_token", "expired", "expires_at", "expires_in"] where original[key] != nil {
                out[key] = updated[key]
            }
            out["last_refresh"] = updated["last_refresh"]
            return out
        }
        out = copyTokenFields(from: updated, onto: original)
        // Other spellings of the same token must not keep the old one.
        for (alias, key) in [("accessToken", "access_token"), ("refreshToken", "refresh_token"), ("key", "access_token"), ("expiresAt", "expires_at")]
        where original[alias] != nil { out[alias] = updated[key] ?? updated[alias] ?? original[alias] }
        for key in ["oidc_client_id", "client_id", "client_secret", "profile_arn", "auth_method", "provider", "email",
                    ClaudeAccountIdentity.accountKey, ClaudeAccountIdentity.organizationKey, ClaudeAccountIdentity.sessionKey]
        where AccountCredentialIdentity.value(original, [key]) == nil || key == ClaudeAccountIdentity.sessionKey {
            if let value = updated[key] { out[key] = value }
        }
        return out
    }

    static func copyTokenFields(from updated: [String: Any], onto original: [String: Any]) -> [String: Any] {
        var out = original
        for key in [
            "access_token", "refresh_token", "id_token",
            "accessToken", "refreshToken",
            "expires_in", "expired", "expires_at", "last_refresh",
            "account_id", "plan_type",
        ] {
            if let value = updated[key] {
                out[key] = value
            }
        }
        return out
    }

    /// Keep native CLI/desktop copies in lockstep after a rotating refresh.
    /// Stale copies reuse the old token and kill the family. Codex is handled by
    /// `propagateRotatedTokens`; Grok, Kiro, Cursor and OpenCode by `ToolLoginSync`.
    static func syncNativeCredentialStores(type: String, oldRefresh: String, updated: [String: Any]) {
        switch type {
        case "claude":
            // Only while Claude Code still holds the exchanged token; it may have moved on by itself.
            guard let native = NativeUsageFetcher.readClaudeAppPayload(), refreshToken(from: native) == oldRefresh,
                  canCopyTokens(from: updated, onto: native) else { return }
            do { try ClaudeCodeStore.live().updateTokens(from: oldRefresh, to: updated) }
            catch { NSLog("[TokenRefresh] Could not give Claude Code the renewed login: %@", error.localizedDescription) }
        case "gemini":
            syncGeminiCredentials(oldRefresh: oldRefresh, updated: updated)
        default:
            break
        }
    }

    private static func syncGeminiCredentials(oldRefresh: String, updated: [String: Any]) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/oauth_creds.json")
        guard var root = NativeUsageFetcher.readAuthPayload(at: url),
              stringValue(root, keys: ["refresh_token", "refreshToken"]) == oldRefresh,
              canCopyTokens(from: updated, onto: root)
        else { return }
        for key in ["access_token", "refresh_token", "id_token"] { root[key] = stringValue(updated, keys: [key]) ?? root[key] }
        if let expiry = accessTokenExpiry(from: updated) { root["expiry_date"] = Int64(expiry.timeIntervalSince1970 * 1000) }
        if writeAuthFile(root, to: url) {
            NSLog("[TokenRefresh] Synced renewed token to ~/.gemini/oauth_creds.json")
        }
    }

    static func canRefresh(file: URL) -> Bool {
        guard let payload = NativeUsageFetcher.readAuthPayload(at: file),
              let type = payload["type"] as? String else { return false }
        let kind = type.lowercased()
        guard renewableKinds.contains(kind) else { return false }
        let flat = flattenedAuth(payload)
        if kind == "claude", stringValue(flat, keys: [parkedRefreshTokenKey]) != nil { return true }
        if (flat["type"] as? String)?.lowercased() == "claude",
           let native = NativeUsageFetcher.readClaudeAppPayload(),
           ClaudeAccountIdentity.mayHold(file: flat, native: native),
           refreshToken(from: native) != nil { return true }
        return refreshToken(from: flat) != nil
    }

    static func accessTokenExpiry(from payload: [String: Any]) -> Date? {
        let flat = flattenedAuth(payload)
        if let token = stringValue(flat, keys: ["access_token", "accessToken", "key"]),
           let exp = jwtExpiry(token)
        {
            return exp
        }
        for key in ["expired", "expires_at", "expiresAt", "expiry"] {
            if let date = parseDateAny(flat[key]) {
                return date
            }
        }
        // Fallback: derive from last_refresh/timestamp + expires_in
        if let expiresIn = (flat["expires_in"] as? NSNumber)?.doubleValue
            ?? (flat["expiresIn"] as? NSNumber)?.doubleValue
            ?? Double(stringValue(flat, keys: ["expires_in", "expiresIn"]) ?? "")
        {
            let baseDate = parseDateAny(flat["last_refresh"])
                ?? parseDateAny(flat["lastRefresh"])
                ?? parseDateAny(flat["timestamp"])
                ?? parseDateAny(flat["created_at"])
            if let baseDate {
                return baseDate.addingTimeInterval(expiresIn)
            }
        }
        return nil
    }

    static func refreshToken(from payload: [String: Any]) -> String? {
        stringValue(flattenedAuth(payload), keys: ["refresh_token", "refreshToken", "refresh"])
    }

    /// Keep `~/.codex/auth.json` + keychain on the newest cli-proxy copy so the
    /// official CLI cannot POST a leftover RT and revoke the family.
    @discardableResult
    static func pushCodexTokensToCLIIfFresher(_ payload: [String: Any]) -> Bool {
        let flat = flattenedAuth(payload)
        guard stringValue(flat, keys: ["access_token"]) != nil else { return false }
        var wrote = false
        let main = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let mainURL = main.appendingPathComponent("auth.json")
        if FileManager.default.fileExists(atPath: mainURL.path),
           let local = NativeUsageFetcher.readCodexAppPayload(),
           NativeUsageFetcher.shouldAdoptCodexCLITokens(local: flat, file: local),
           writeCodexCLITokens(from: flat, to: mainURL, codexHome: main) { wrote = true }
        for codexHome in InstanceSessions.codexHomes() {
            guard let local = InstanceSessions.codexPayload(home: codexHome),
                  NativeUsageFetcher.shouldAdoptCodexCLITokens(local: flat, file: local) else { continue }
            if writeCodexCLITokens(from: flat, to: codexHome.appendingPathComponent("auth.json"), codexHome: codexHome) {
                wrote = true
            }
        }
        return wrote
    }

    @discardableResult
    private static func writeCodexCLITokens(
        from updated: [String: Any],
        to url: URL,
        codexHome: URL
    ) -> Bool {
        guard let existing = try? PrivateFile.readJSON(at: url) else { return false }
        let root = CodexWorkspaceCredentials.authFile(existing: existing, tokens: updated)
        guard writeAuthFile(root, to: url) else { return false }
        _ = CodexWorkspaceCredentials.writeKeychain(authFileJSON: root, codexHome: codexHome)
        return true
    }

    // MARK: - Provider refresh

    static func openAIRefreshFields(refreshToken: String) -> [String: String] {
        [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": openAIClientID,
            "scope": openAIRefreshScope,
        ]
    }

    /// The switch path's exchange. The caller holds the account's renewal lock and saves the answer.
    static func refreshOpenAIGrant(refreshToken: String) async -> OAuthGrantResult {
        await grant(kind: "codex", payload: ["type": "codex", "refresh_token": refreshToken])
    }

    /// Claude Code and VibeRouter cannot both POST the same rotating refresh token.
    /// A leftover RT is rejected (or reused) and Anthropic revokes the family —
    /// `claude` then prints "Login expired · Please run /login".
    static func shouldNetworkRefreshClaude(
        payload: [String: Any],
        native: [String: Any]?,
        claudeCodeOwner: () -> [String: Any]? = { NativeUsageFetcher.claudeCodeAccount() }
    ) -> Bool {
        // An unreadable Keychain is not "no Claude Code": ~/.claude.json still
        // names its account, and that account's family stays Claude Code's.
        guard let native else {
            guard let owner = claudeCodeOwner() else { return true }
            return !AccountCredentialIdentity.mayBeSameAccount(payload, owner)
        }
        let local = flattenedAuth(native)
        let file = flattenedAuth(payload)
        guard stringValue(local, keys: ["access_token", "refresh_token"]) != nil else {
            return true
        }
        return !ClaudeAccountIdentity.mayHold(file: file, native: local)
    }

    /// Where a native client's refresh token is kept while that client owns the
    /// family. Neither VibeRouter nor the bundled proxy POSTs this key, but the
    /// account stays renewable once the client signs into someone else: dropping
    /// the token outright orphaned the file when Claude Code switched accounts.
    static let parkedRefreshTokenKey = "viberouter_parked_refresh_token"

    /// Keep `refresh` aside and remove any usable refresh token. True when `payload` changed.
    @discardableResult
    static func parkRefreshToken(_ refresh: String?, in payload: inout [String: Any]) -> Bool {
        let refresh = refresh ?? refreshToken(from: payload)
        var changed = false
        for key in ["refresh_token", "refreshToken"] where payload[key] != nil {
            payload.removeValue(forKey: key)
            changed = true
        }
        if let refresh, !refresh.isEmpty, payload[parkedRefreshTokenKey] as? String != refresh {
            payload[parkedRefreshTokenKey] = refresh
            changed = true
        }
        return changed
    }

    /// Hand a parked refresh token back to VibeRouter once no native client owns it.
    @discardableResult
    static func restoreParkedRefreshToken(in payload: inout [String: Any]) -> Bool {
        guard let parked = stringValue(payload, keys: [parkedRefreshTokenKey]) else { return false }
        payload.removeValue(forKey: parkedRefreshTokenKey)
        if refreshToken(from: payload) == nil { payload["refresh_token"] = parked }
        return true
    }

    /// Public Grok CLI OIDC client (same id Grok Build stores under `oidc_client_id`).
    static let xAIGrokClientID = "b1a00492-073a-47ea-816f-4c329264a828"
    /// OIDC discovery (`/.well-known/openid-configuration`) lists `/oauth2/token`.
    /// The legacy `/oauth/token` path is Cloudflare 403 and must not be first.
    static let xAITokenEndpoints = [
        "https://auth.x.ai/oauth2/token",
        "https://auth.x.ai/oauth/token",
    ]

    static func xAIClientID(from payload: [String: Any]) -> String {
        if let id = stringValue(payload, keys: ["oidc_client_id", "client_id"]), !id.isEmpty {
            return id
        }
        if let token = stringValue(payload, keys: ["access_token", "key"]) {
            if let id = jwtClaimString(token, key: "client_id"), !id.isEmpty { return id }
            if let id = jwtClaimString(token, key: "aud"), !id.isEmpty { return id }
        }
        return xAIGrokClientID
    }

    private static func writeAuthFile(_ payload: [String: Any], to file: URL) -> Bool { AccountFile.write(payload, to: file) }

    private static func stringValue(_ json: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = json[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    static func parseDateAny(_ value: Any?) -> Date? {
        guard let value else { return nil }
        if let date = value as? Date { return date }
        if let num = value as? NSNumber {
            let t = num.doubleValue
            if t > 1_000_000_000_000 {
                return Date(timeIntervalSince1970: t / 1000.0)
            } else if t > 1_000_000_000 {
                return Date(timeIntervalSince1970: t)
            }
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let t = Double(trimmed) {
                if t > 1_000_000_000_000 {
                    return Date(timeIntervalSince1970: t / 1000.0)
                } else if t > 1_000_000_000 {
                    return Date(timeIntervalSince1970: t)
                }
            }
            return parseDate(trimmed)
        }
        return nil
    }

    private static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        for formatter in isoFormatters {
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    private static func accessTokenIssuedAt(from payload: [String: Any]) -> Date? {
        guard let token = stringValue(payload, keys: ["access_token", "accessToken", "key"]) else {
            return nil
        }
        return jwtClaimDate(token, key: "iat")
    }

    private static func jwtExpiry(_ token: String) -> Date? {
        jwtClaimDate(token, key: "exp")
    }

    private static func jwtClaimDate(_ token: String, key: String) -> Date? {
        guard let json = jwtPayload(token) else { return nil }
        if let value = json[key] as? TimeInterval {
            return Date(timeIntervalSince1970: value)
        }
        if let value = json[key] as? Int {
            return Date(timeIntervalSince1970: TimeInterval(value))
        }
        return nil
    }

    private static func jwtClaimString(_ token: String, key: String) -> String? {
        guard let json = jwtPayload(token),
              let value = json[key] as? String
        else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 {
            payload += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// One OAuth grant per provider and refresh token, shared by concurrent callers.
/// Reusing a rotated token can revoke the account's whole session.
actor OAuthRefreshFlight {
    static let shared = OAuthRefreshFlight()
    private var inflight: [String: Task<TokenRefreshService.OAuthGrantResult, Never>] = [:]
    private var blockedUntil: [String: Date] = [:]

    func block(token: String, until: Date) {
        blockedUntil[token] = until
    }

    func run(
        token: String,
        now: Date = Date(),
        work: @Sendable @escaping () async -> TokenRefreshService.OAuthGrantResult
    ) async -> TokenRefreshService.OAuthGrantResult {
        if let existing = inflight[token] {
            return await existing.value
        }
        guard now >= (blockedUntil[token] ?? .distantPast) else { return .failed }
        let task = Task { await work() }
        inflight[token] = task
        let result = await task.value
        inflight[token] = nil
        return result
    }
}
