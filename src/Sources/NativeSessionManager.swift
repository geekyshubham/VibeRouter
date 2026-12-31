import AppKit
import Foundation
import Security

/// Identity of whatever account is *currently live* in a native tool.
struct NativeSessionIdentity: Equatable {
    let email: String?
    let accountID: String?
    let plan: String?

    var label: String { email ?? accountID ?? "unknown" }
}

enum NativeSwitchOutcome: Equatable {
    case switched(message: String)
    case failure(message: String)
}

/// Where an Antigravity switch landed besides the IDE: the agy CLI and T3 Code's agy ACP profiles.
struct AntigravitySideStores: Equatable {
    let cli: AntigravityCLIToken.WriteResult
    let acp: AntigravityACPToken.ApplyResult
}

/// Detects which account is active in the native CLI/desktop tools and switches the
/// active session by rewriting the native auth files and (optionally) restarting the
/// associated desktop app. Terminal sessions and isolated copies are never closed.
///
/// VibeRouter stores accounts as CLIProxy auth files under `~/.cli-proxy-api/`; this
/// manager translates a selected account's tokens into the *native* auth location
/// (`~/.codex/auth.json`, `~/.claude/.credentials.json`, `~/.gemini/oauth_creds.json`,
/// Antigravity IDE `state.vscdb` + Cockpit `current_account.json`).
///
/// For ChatGPT/Codex, one OAuth login can own **multiple** workspaces (Go + Team/Enterprise).
/// `switchTo(..., chatGPTAccountID:)` writes that membership's id into `tokens.account_id`
/// so Codex/ChatGPT actually run under the chosen subscription — not always JWT "go".
final class NativeSessionManager: ObservableObject {
    static let shared = NativeSessionManager()

    /// Detected live identity per provider (nil = none / not logged in).
    @Published private(set) var currentByProvider: [ServiceType: NativeSessionIdentity] = [:]
    /// `AuthAccount.id`s that are the live native session (for hiding the Switch button).
    @Published private(set) var currentAccountIDs: Set<String> = []
    @Published private(set) var isRefreshing = false

    private let fileManager = FileManager.default
    private var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    private var authDirectory: URL { TokenRefreshService.liveAuthDirectory }

    /// Providers we can both detect and switch.
    /// Antigravity uses its own IDE state DB + Cockpit pointer — not Gemini's
    /// `~/.gemini/google_accounts.json`.
    static let switchableProviderIDs: Set<String> = ["codex", "claude", "gemini", "antigravity", "cursor", "kiro"]

    func supportsSwitching(_ type: ServiceType) -> Bool {
        guard let id = type.usageProviderID else { return false }
        return Self.switchableProviderIDs.contains(id)
    }

    func isCurrent(_ account: AuthAccount) -> Bool {
        currentAccountIDs.contains(account.id)
    }

    /// True when the native Codex session is already on this ChatGPT workspace/subscription.
    func isCurrentSubscription(_ account: AuthAccount, chatGPTAccountID: String?) -> Bool {
        guard account.type == .codex else { return isCurrent(account) }
        guard let identity = currentByProvider[.codex] else { return false }
        guard matches(account, identity) else { return false }
        guard let wanted = chatGPTAccountID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !wanted.isEmpty
        else {
            // No explicit membership: "current login" if email/account matches.
            return true
        }
        return identity.accountID?.caseInsensitiveCompare(wanted) == .orderedSame
    }

    func currentIdentity(for type: ServiceType) -> NativeSessionIdentity? {
        currentByProvider[type]
    }

    // MARK: - Detection

    /// Reads the native auth locations off the main thread and matches them against the
    /// provided VibeRouter accounts. Cheap (small files + one keychain read for Claude).
    func refresh(accounts: [ServiceType: [AuthAccount]]) {
        isRefreshing = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let (identities, ids) = await self.detectAll(accounts: accounts)
            await MainActor.run {
                self.currentByProvider = identities
                self.currentAccountIDs = ids
                self.isRefreshing = false
            }
        }
    }

    /// Awaitable detection for command-line callers that must print a complete snapshot.
    @MainActor
    func refreshNow(accounts: [ServiceType: [AuthAccount]]) async {
        isRefreshing = true
        let (identities, ids) = await Task.detached(priority: .utility) { [self] in
            await detectAll(accounts: accounts)
        }.value
        currentByProvider = identities
        currentAccountIDs = ids
        isRefreshing = false
    }

    /// Re-read one provider's native login now and mark which of `accounts` it is.
    /// Prior "current" markers for this provider's filenames are dropped, so a sibling
    /// Team login does not keep showing Active for a frame after a switch.
    @MainActor
    func redetectCurrent(_ type: ServiceType, among accounts: [AuthAccount]) {
        guard let identity = detectIdentity(for: type) else { return }
        currentByProvider[type] = identity
        let prefix = type.rawValue.lowercased()
        var next = currentAccountIDs.filter { id in
            let lower = id.lowercased()
            if lower.hasPrefix(prefix) { return false }
            if type == .codex, lower.hasPrefix("codex-seat") { return false }
            return true
        }
        for account in accounts where matches(account, identity) {
            next.insert(account.id)
        }
        currentAccountIDs = next
    }

    private func detectAll(
        accounts: [ServiceType: [AuthAccount]]
    ) async -> ([ServiceType: NativeSessionIdentity], Set<String>) {
        var identities: [ServiceType: NativeSessionIdentity] = [:]
        var ids = Set<String>()

        for type in ServiceType.allCases {
            guard let providerID = type.usageProviderID,
                  Self.switchableProviderIDs.contains(providerID),
                  let identity = detectIdentity(for: type)
            else { continue }
            identities[type] = identity

            // Mark every matching seat file (Codex can have Go + Team rows for one email).
            for account in accounts[type] ?? [] where matches(account, identity) {
                ids.insert(account.id)
            }
        }
        return (identities, ids)
    }

    private func detectIdentity(for type: ServiceType) -> NativeSessionIdentity? {
        switch type {
        case .codex: return detectCodexIdentity()
        case .claude: return detectClaudeIdentity()
        case .gemini: return detectGoogleIdentity()
        case .antigravity: return detectAntigravityIdentity()
        case .cursor: return detectCursorIdentity()
        case .kiro:
            guard let payload = KiroCLISession.currentPayload() else { return nil }
            return NativeSessionIdentity(email: KiroAccountIdentity.email(payload),
                accountID: KiroAccountIdentity.key(payload), plan: nil)
        default: return nil
        }
    }

    private func detectCodexIdentity() -> NativeSessionIdentity? {
        let url = home.appendingPathComponent(".codex/auth.json")
        guard let json = readJSON(url) else { return nil }
        let tokens = (json["tokens"] as? [String: Any]) ?? json
        let access = tokens["access_token"] as? String
        let claims = access.flatMap(Self.decodeJWT)
        let accountID = (tokens["account_id"] as? String)
            ?? Self.openAIAccountID(from: claims)
        let email = Self.openAIEmail(from: claims)
        let plan = Self.openAIPlan(from: claims)
        guard accountID != nil || email != nil else { return nil }
        return NativeSessionIdentity(email: email, accountID: accountID, plan: plan)
    }

    private func detectClaudeIdentity() -> NativeSessionIdentity? {
        // The Keychain item is the login. ~/.claude.json only describes it and can name an earlier account.
        if let native = NativeUsageFetcher.readClaudeAppPayload() {
            return NativeSessionIdentity(
                email: AccountCredentialIdentity.email(native) ?? nonEmpty(native[ClaudeAccountIdentity.claimedEmailKey]),
                accountID: nonEmpty(native[ClaudeAccountIdentity.accountKey]), plan: nil)
        }
        guard !NativeUsageFetcher.claudeSessionIsAbsent(), let owner = NativeUsageFetcher.claudeCodeAccount() else { return nil }
        return NativeSessionIdentity(email: nonEmpty(owner["email"]),
                                     accountID: nonEmpty(owner[ClaudeAccountIdentity.accountKey]), plan: nil)
    }

    private func detectGoogleIdentity() -> NativeSessionIdentity? {
        let url = home.appendingPathComponent(".gemini/google_accounts.json")
        guard let json = readJSON(url) else { return nil }
        guard let active = json["active"] as? String, !active.isEmpty else { return nil }
        return NativeSessionIdentity(email: active, accountID: nil, plan: nil)
    }

    private func detectAntigravityIdentity() -> NativeSessionIdentity? {
        // The IDE's own login decides. The pointer file only records VibeRouter's or Cockpit's
        // last switch, and stays behind when the user signs in to the IDE itself.
        let token = VscdbStore.readString(dbURL: antigravityStateDBURL, key: Self.antigravityOAuthTokenKey)
        let refresh = token.flatMap(Self.parseAntigravityRefreshToken)
        let files = (try? fileManager.contentsOfDirectory(at: authDirectory, includingPropertiesForKeys: nil)) ?? []
        let owner = refresh.flatMap { refresh in
            files.lazy.compactMap(self.readJSON).first {
                ($0["type"] as? String)?.lowercased() == "antigravity" && TokenRefreshService.refreshToken(from: $0) == refresh
            }
        }
        if let email = owner.flatMap(AccountCredentialIdentity.email) ?? readAntigravityIDEEmail() ?? readAntigravityCurrentEmail() {
            return NativeSessionIdentity(email: email, accountID: nil, plan: nil)
        }
        return token == nil ? nil : NativeSessionIdentity(email: nil, accountID: nil, plan: nil)
    }

    private func detectCursorIdentity() -> NativeSessionIdentity? {
        let db = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        let email = VscdbStore.readString(dbURL: db, key: "cursorAuth/cachedEmail")
            ?? VscdbStore.readString(dbURL: db, key: "cursor.email")
        let token = VscdbStore.readString(dbURL: db, key: "cursorAuth/accessToken")
        guard email != nil || token != nil else { return nil }
        let plan = VscdbStore.readString(dbURL: db, key: "cursorAuth/stripeMembershipType")
        return NativeSessionIdentity(email: email, accountID: nil, plan: plan)
    }

    /// The login the Antigravity app holds, as a saved account would store it.
    static func antigravityLogin() -> [String: Any]? {
        guard let value = VscdbStore.readString(dbURL: shared.antigravityStateDBURL, key: antigravityOAuthTokenKey),
              let access = parseAntigravityAccessToken(fromOAuthTokenValue: value) else { return nil }
        var login: [String: Any] = ["type": "antigravity", "access_token": access, "expired": isoNow()]
        login["refresh_token"] = parseAntigravityRefreshToken(fromOAuthTokenValue: value)
        login["email"] = antigravityEmail()
        return login
    }

    static func antigravityEmail() -> String? { shared.detectAntigravityIdentity()?.email }

    private func readAntigravityCurrentEmail() -> String? {
        let url = home.appendingPathComponent(".antigravity_cockpit/current_account.json")
        guard let json = readJSON(url),
              let email = nonEmpty(json["email"])
        else { return nil }
        return email
    }

    private func readAntigravityIDEEmail() -> String? {
        guard let raw = VscdbStore.readString(dbURL: antigravityStateDBURL, key: Self.antigravityUserStatusKey) else { return nil }
        return Self.extractEmailFromAntigravityUserStatus(raw)
    }

    private func matches(_ account: AuthAccount, _ identity: NativeSessionIdentity) -> Bool {
        if account.type == .kiro {
            guard let stored = readJSON(account.filePath), let native = KiroCLISession.currentPayload() else { return false }
            return KiroAccountIdentity.sameAccount(stored, native)
        }
        if account.type == .claude {
            // One address can hold several organisations, so the email alone does not decide.
            guard let stored = readJSON(account.filePath) else { return false }
            if let native = NativeUsageFetcher.readClaudeAppPayload() { return ClaudeAccountIdentity.mayHold(file: stored, native: native) }
            return NativeUsageFetcher.claudeCodeAccount().map { AccountCredentialIdentity.mayBeSameAccount(stored, $0) } ?? false
        }
        return Self.matchesSession(
            accountType: account.type,
            accountEmail: account.email,
            accountSeatID: codexAccountID(from: account),
            identity: identity
        )
    }

    /// Pure session match used by detection + tests.
    ///
    /// Codex: seat id distinguishes Go vs Team for one login. Email distinguishes two
    /// people on the same Team org (shared `chatgpt_account_id`) — without email, both
    /// would show as the "Active" native session.
    static func matchesSession(
        accountType: ServiceType,
        accountEmail: String?,
        accountSeatID: String?,
        identity: NativeSessionIdentity
    ) -> Bool {
        if accountType == .codex {
            let fileID = accountSeatID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let identityID = identity.accountID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let seatMatch: Bool = {
                guard let fileID, let identityID else { return false }
                return fileID.caseInsensitiveCompare(identityID) == .orderedSame
            }()

            let emailMatch: Bool? = {
                guard let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !email.isEmpty,
                      let other = identity.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !other.isEmpty
                else { return nil }
                return email == other
            }()

            if seatMatch {
                // Same org seat: only the native login email is "current".
                return emailMatch == true
            }
            // Different seats (seat known on both sides) never match by email alone.
            if fileID != nil, identityID != nil {
                return false
            }
            // No seat id on either side — fall through to email.
            return emailMatch == true
        }
        if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let other = identity.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           email.contains("@"), other.contains("@"),
           email == other
        {
            return true
        }
        return false
    }

    private func codexAccountID(from account: AuthAccount) -> String? {
        guard let payload = readJSON(account.filePath) else { return nil }
        if let access = payload["access_token"] as? String,
           let id = Self.openAIAccountID(from: Self.decodeJWT(access)),
           !id.isEmpty
        {
            return id
        }
        if let id = payload["account_id"] as? String {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    // MARK: - Switching

    /// What switching to `account` would close. Ask before calling `switchTo` when `summary` is not nil.
    func switchImpact(for account: AuthAccount) -> SwitchImpact {
        let app = DesktopApp(for: account.type)
        var bundles: [String: String?] = [:]
        let counts = RunningProcess.count(account.type, bundleIDs: app?.bundleIDs ?? [], in: RunningProcess.all(), home: home.path) { path in
            if let known = bundles[path] { return known }
            let id = Bundle(path: path)?.bundleIdentifier
            bundles[path] = id
            return id
        }
        return SwitchImpact(appName: app?.name, appIsRunning: app?.isRunning ?? false, runningSessions: counts.main,
                            isolatedSessions: counts.isolated, willRestartApp: AppSettings.shared.restartAppOnSwitch)
    }

    /// Switch the native session to `account`.
    /// - Parameter chatGPTAccountID: For Codex multi-subscription logins, the membership /
    ///   workspace id whose **JWT-scoped** tokens must be written (Team/Enterprise vs Go).
    ///   Pinning `tokens.account_id` alone is not enough — the access token must belong to that seat
    ///   (same model as Cockpit Tools' per-seat account store).
    /// - Parameter subscriptionLabel: Human label for the toast (e.g. "ChatGPT Business · CR").
    /// - Parameter restartApp: Close the desktop app if it is running, and open it again afterwards.
    /// - Parameter automatic: True for Antigravity auto-switch. Any other switch is the
    ///   user's choice, and auto-switch leaves it in place.
    @MainActor
    func switchTo(
        _ account: AuthAccount,
        chatGPTAccountID: String? = nil,
        subscriptionLabel: String? = nil,
        restartApp: Bool,
        automatic: Bool = false
    ) async -> NativeSwitchOutcome {
        let type = account.type
        guard supportsSwitching(type) else {
            return .failure(message: "Switching \(type.displayName) is not supported yet.")
        }
        guard let stored = readJSON(account.filePath) else {
            return .failure(message: "Could not read the saved login for \(account.baseDisplayName). Sign in to it again.")
        }
        guard AccountCredentialIdentity.isConsistent(stored) else {
            return .failure(message: "The login saved for \(account.baseDisplayName) belongs to another account. Sign in to it again, then switch.")
        }
        // Codex may still have a good login for another workspace of the same address.
        if type != .codex, let reason = AccountHealth.needsSignInReason(account.id) { return .failure(message: reason) }

        // The pause after a refusal is for background reads. This one the user asked for.
        if !automatic { NativeKeychain.SecurityTool.retryAfterRefusal() }

        let app = DesktopApp(for: type)
        let appWasRunning = app?.isRunning ?? false
        if type == .cursor, appWasRunning, !restartApp {
            return .failure(message: "Cursor is open and would put its old login back. Quit Cursor, then switch again.")
        }

        // Get everything ready while the app is still open, so a login that cannot be used never closes it.
        if let problem = await prepare(account) { return .failure(message: problem) }

        var closed: [URL] = []
        if let app, app.savesLoginOnQuit, appWasRunning, restartApp {
            guard let urls = await app.quit() else {
                return .failure(message: "\(app.name) did not close, so nothing was switched. Save your work and quit \(app.name), then switch again.")
            }
            closed = urls
        }

        // Disk + Keychain writes run off the main thread (the `security` subprocess can
        // block for ~100ms). Only the AppKit app-restart below stays on the main actor.
        let email = account.email
        let preferredAccountID = chatGPTAccountID?.nilIfEmpty
        let written: Result<AntigravitySideStores?, Error> = await Task.detached(priority: .userInitiated) { [self] in
            do {
                return .success(try await write(account, preferredAccountID: preferredAccountID, email: email))
            } catch {
                return .failure(error)
            }
        }.value
        let sideStores: AntigravitySideStores?
        switch written {
        case .success(let stores): sideStores = stores
        case .failure(let error):
            _ = await DesktopApp.open(closed)
            return .failure(message: "Nothing was switched. \(error.localizedDescription)")
        }

        // Recorded before the next suspension point, so a quota sweep that runs while
        // the app relaunches already sees the user's choice.
        if !automatic { AntigravityAutoRouter.noteManualSwitch(to: account) }

        var desktopNote = ""
        if type == .claude {
            let uuid = readJSON(account.filePath).flatMap { nonEmpty($0[ClaudeAccountIdentity.accountKey]) }
            let stillOpen = app?.isRunning ?? false
            desktopNote = await Task.detached(priority: .userInitiated) {
                Self.switchClaudeDesktop(to: uuid, appRunning: stillOpen, label: account.baseDisplayName)
            }.value
        }

        // Update live identity from disk immediately (full account list refresh follows via UI).
        redetectCurrent(type, among: [account])

        var msg = "Switched \(type.displayName) to \(subscriptionLabel?.nilIfEmpty ?? account.baseDisplayName)."
        if let app, appWasRunning {
            if !restartApp {
                // `desktopNote` says it for Claude, whose app has a login of its own.
                if type != .claude { msg += " Restart \(app.name) to use it." }
            } else {
                // Codex reads its login only at launch, so it can stay open until the login is written.
                if closed.isEmpty { closed = await app.quit() ?? [] }
                if closed.isEmpty { msg += " \(app.name) is still open; restart it to use the new account." }
                else if await DesktopApp.open(closed) { msg += " \(app.name) was restarted." }
                else { msg += " Open \(app.name) again to use it." }
            }
        }
        if type == .kiro { msg += " Start a new Kiro CLI session to use it there." }
        else if [.codex, .claude, .gemini].contains(type) { msg += " Terminal sessions use it after you restart them." }
        msg += desktopNote
        switch sideStores?.cli {
        case .updated:
            msg += " The agy command was switched too; restart its running sessions."
        case .unrecognized, .writeFailed:
            msg += " The agy command could not be switched and stays on its previous account."
        case .notSignedIn, nil:
            break
        }
        switch sideStores?.acp {
        case .updated:
            msg += " T3 Code's Antigravity was switched too; start a new thread to use it."
        case .missingRefreshToken, .writeFailed:
            msg += " T3 Code's Antigravity could not be switched and stays on its previous account."
        case .noProfiles, nil:
            break
        }
        return .switched(message: msg)
    }

    /// Renew and identify the login before anything is closed. Returns what to tell the user when it cannot be used.
    private func prepare(_ account: AuthAccount) async -> String? {
        let file = account.filePath
        switch account.type {
        case .codex:
            return nil // `resolveFresh` picks and renews the login of the chosen workspace.
        case .claude:
            // Claude Code renews this login itself afterwards, but the lookup below needs a working token.
            _ = await TokenRefreshService.refreshAccountFile(file)
            if let native = NativeUsageFetcher.readClaudeAppPayload(waitingUpTo: 20, fresh: true) {
                await ClaudeAccountIdentity.identifyFiles(in: authDirectory, native: native)
            }
            guard let stored = readJSON(file) else { return "Could not read the saved login for \(account.baseDisplayName)." }
            if stored[ClaudeAccountIdentity.oauthAccountKey] == nil {
                guard let access = AccountCredentialIdentity.access(TokenRefreshService.flattenedAuth(stored)),
                      let profile = await ClaudeAccountIdentity.fetchProfile(access: access) else {
                    return AccountHealth.needsSignInReason(account.id)
                        ?? "Could not look up \(account.baseDisplayName) at Anthropic. Check your connection, then switch again."
                }
                ClaudeAccountIdentity.record(profile, access: access, in: file)
            }
            return AccountHealth.needsSignInReason(account.id)
        default:
            if await TokenRefreshService.refreshAccountFile(file) { return nil }
            return AccountHealth.needsSignInReason(account.id)
                ?? "Could not renew the login for \(account.baseDisplayName). Check your connection, then switch again."
        }
    }

    /// Everything a switch writes. Throws with the previous login still in place.
    private func write(_ account: AuthAccount, preferredAccountID: String?, email: String?) async throws -> AntigravitySideStores? {
        let type = account.type, file = account.filePath
        try await keepOutgoingLogin(type)
        guard let seed = readJSON(file).map(TokenRefreshService.flattenedAuth) else { throw SwitchError.missingLogin }
        if type == .codex {
            try await writeCodexAuth(from: seed, preferredAccountID: preferredAccountID, email: email, alsoUpdateAuthFile: file)
            return nil
        }
        // A renewal between reading the login and writing it would hand the app a used token.
        let key = TokenRefreshService.lockKey(kind: type.rawValue, payload: seed)
        let result: Result<AntigravitySideStores?, Error>? = await AccountRenewal.withLock(key) { [self] in
            Result {
                guard let current = readJSON(file).map(TokenRefreshService.flattenedAuth) else { throw SwitchError.missingLogin }
                switch type {
                case .claude: try writeClaudeAuth(from: current)
                case .gemini: try writeGoogleAuth(from: current, email: email)
                case .antigravity: return try writeAntigravityAuth(from: current, email: email)
                case .cursor:
                    guard let rows = CursorState.rows(for: current) else { throw SwitchError.missingLogin }
                    try VscdbStore.writeStrings(dbURL: home.appendingPathComponent(CursorState.path), rows)
                case .kiro: try KiroCLISession.apply(current)
                default: throw SwitchError.missingLogin
                }
                return nil
            }
        }
        guard let result else { throw SwitchError.resolveFailed("This account is being renewed right now. Try again in a minute.") }
        return try result.get()
    }

    /// A tool holds one login. Before it is replaced, its newest tokens go back to the saved account,
    /// and a login VibeRouter does not know yet is saved as a new one.
    private func keepOutgoingLogin(_ type: ServiceType) async throws {
        let files = ((try? fileManager.contentsOfDirectory(at: authDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && (readJSON($0)?["type"] as? String)?.lowercased() == type.rawValue }
        switch type {
        case .codex:
            for file in files { NativeUsageFetcher.overlayCodexCLICredentialsIfFresher(onto: file) }
        case .claude:
            // Claude Code rotates its token, so an unread session would be lost for good.
            guard NativeUsageFetcher.readClaudeAppPayload(waitingUpTo: 20, fresh: true) != nil
                || NativeUsageFetcher.claudeSessionIsAbsent() else {
                let status = NativeKeychain.read(service: "Claude Code-credentials").status
                throw status == errSecSuccess ? ClaudeCodeStore.Failure.damagedItem : .unavailable
            }
            NativeUsageFetcher.overlayClaudeCLICredentials(inDirectory: authDirectory)
        case .cursor, .kiro:
            let copies = ToolLoginSync.copies(kind: type.rawValue)
            for file in files { await ToolLoginSync.pull(onto: file, kind: type.rawValue, copies: copies) }
        default: break
        }
        if case .failure(let message)? = ConfiguredAccountImporter.keepUnsavedLogin(of: type, authDirectory: authDirectory) {
            throw SwitchError.resolveFailed("The login \(type.displayName) uses now could not be saved first. \(message)")
        }
    }

    // MARK: - Native writers

    private func writeCodexAuth(
        from src: [String: Any],
        preferredAccountID: String? = nil,
        email: String? = nil,
        alsoUpdateAuthFile: URL? = nil
    ) async throws {
        // Resolve a token lineage whose JWT is scoped to the target seat, refreshing if needed
        // (same as Cockpit prepare_account_for_injection before inject).
        // Do not call materializeSeatAuthFiles here in a loop — one persist of the resolved seat
        // is enough and avoids FSEvent thrash.
        let resolved: CodexWorkspaceCredentials.Payload
        switch await CodexWorkspaceCredentials.resolveFresh(
            preferredAccountID: preferredAccountID,
            seed: src,
            email: email
        ) {
        case .success(let payload):
            resolved = payload
        case .failure(let err):
            throw SwitchError.resolveFailed(err.localizedDescription)
        }

        let access = resolved.accessToken
        let accountID = resolved.accountID

        let url = home.appendingPathComponent(".codex/auth.json")
        var tokens: [String: Any] = [
            "access_token": access,
            "account_id": accountID,
        ]
        if let idToken = resolved.idToken { tokens["id_token"] = idToken }
        if let refresh = resolved.refreshToken { tokens["refresh_token"] = refresh }

        let out = CodexWorkspaceCredentials.authFile(existing: try PrivateFile.readJSON(at: url), tokens: tokens)
        let backup = LoginBackup()
        try backup.keep(url)
        // Official Codex CLI/desktop read "Codex Auth" keychain first (Cockpit writes both).
        let codexHome = home.appendingPathComponent(".codex")
        do {
            try PrivateFile.writeJSON(out, to: url)
            if !CodexWorkspaceCredentials.writeKeychain(authFileJSON: out, codexHome: codexHome),
               CodexWorkspaceCredentials.readKeychain(codexHome: codexHome) != nil {
                throw NativeKeychain.WriteError.refused
            }
        } catch {
            backup.restore()
            throw error
        }
        backup.discard()

        // Persist BOTH seats: snapshot outgoing, write incoming seat file, update active auth file.
        if let alsoUpdateAuthFile {
            try snapshotOutgoingCodexSeat(from: src, beforeWriting: resolved, near: alsoUpdateAuthFile)
            _ = CodexWorkspaceCredentials.persistSeat(resolved)

            var updated = src
            updated["access_token"] = resolved.accessToken
            if let refresh = resolved.refreshToken { updated["refresh_token"] = refresh }
            if let idToken = resolved.idToken { updated["id_token"] = idToken }
            updated["account_id"] = resolved.accountID
            if let plan = resolved.planType { updated["plan_type"] = plan }
            if let mail = resolved.email ?? email { updated["email"] = mail }
            updated["last_refresh"] = Self.isoNow()
            updated["type"] = "codex"
            // Switching the native workspace must not turn the source account's
            // managed file into the destination account. Its snapshot stays intact.
            if !AccountCredentialIdentity.hasConflict(src, updated) {
                _ = AccountFile.write(updated, to: alsoUpdateAuthFile)
            }
            // The keep-alive timer may have renewed this login while it was being written.
            if let latest = readJSON(alsoUpdateAuthFile), TokenRefreshService.sameCodexSeat(latest, as: updated) {
                TokenRefreshService.pushCodexTokensToCLIIfFresher(latest)
            }

            // Durable per-seat file already written via persistSeat above.
        }
    }

    /// When leaving seat A for seat B, persist A under `codex-seat-{accountID}.json`.
    private func snapshotOutgoingCodexSeat(
        from src: [String: Any],
        beforeWriting incoming: CodexWorkspaceCredentials.Payload,
        near authFile: URL
    ) throws {
        guard let outgoingAccess = nonEmpty(src["access_token"]) else { return }
        let outgoingID = CodexWorkspaceCredentials.chatgptAccountID(from: outgoingAccess)
            ?? nonEmpty(src["account_id"])
        guard let outgoingID,
              outgoingID.caseInsensitiveCompare(incoming.accountID) != .orderedSame
        else { return }

        let plan = CodexWorkspaceCredentials.chatgptPlanType(from: outgoingAccess)
            ?? nonEmpty(src["plan_type"])
        let email = nonEmpty(src["email"])
            ?? JWTEmailExtractor.email(from: nonEmpty(src["id_token"]))
            ?? JWTEmailExtractor.email(from: outgoingAccess)

        var snap = src
        snap["type"] = "codex"
        snap["account_id"] = outgoingID
        if let plan { snap["plan_type"] = plan }
        if let email { snap["email"] = email }

        let seatURL = authFile.deletingLastPathComponent()
            .appendingPathComponent(AccountCredentialIdentity.filename(snap))
        // Prefer not to clobber a fresher live seat file with an older snapshot.
        if let existing = readJSON(seatURL),
           let existingAccess = nonEmpty(existing["access_token"]),
           let existingExp = CodexWorkspaceCredentials.accessTokenExpiry(existingAccess),
           let outgoingExp = CodexWorkspaceCredentials.accessTokenExpiry(outgoingAccess),
           existingExp > outgoingExp
        {
            return
        }
        try AccountCredentialStore.save(snap, in: authFile.deletingLastPathComponent())
    }

    /// Swap the Claude desktop app's claude.ai login. Returns a note for the switch message.
    nonisolated static func switchClaudeDesktop(
        to accountUuid: String?,
        appRunning: Bool,
        label: String,
        session: ClaudeDesktopSession = .live
    ) -> String {
        guard FileManager.default.fileExists(atPath: session.appSupport.path) else { return "" }
        guard !appRunning else {
            return " The Claude app was open, so it kept its login; quit it and switch again to change it too."
        }
        guard let accountUuid else {
            return " The Claude app kept its login because \(label) could not be looked up."
        }
        do {
            switch try session.switchTo(accountUuid: accountUuid) {
            case .restored:
                return " Claude app signed in as \(label)."
            case .needsSignIn:
                return " Sign in to the Claude app as \(label) once; VibeRouter keeps that login for later switches."
            }
        } catch {
            return " Could not switch the Claude app: \(error.localizedDescription)"
        }
    }

    private func writeClaudeAuth(from src: [String: Any]) throws {
        // Already signed in: Claude Code holds the newest tokens of this account itself.
        if let native = NativeUsageFetcher.readClaudeAppPayload(), ClaudeAccountIdentity.isSameLogin(file: src, native: native) { return }
        guard let session = ClaudeCodeStore.session(from: src),
              let account = src[ClaudeAccountIdentity.oauthAccountKey] as? [String: Any] else { throw SwitchError.missingLogin }
        try ClaudeCodeStore.live().install(session: session, account: account)
        // The Keychain now names the incoming account: release the outgoing
        // account's parked token and park the one Claude Code now owns.
        NativeUsageFetcher.overlayClaudeCLICredentials(inDirectory: authDirectory)
    }

    /// `src` is flattened: Gemini sign-ins keep their tokens in a nested object.
    static func geminiCredentials(from src: [String: Any]) -> [String: Any]? {
        guard let access = AccountCredentialIdentity.value(src, ["access_token"]),
              let refresh = AccountCredentialIdentity.value(src, ["refresh_token"]) else { return nil }
        var creds: [String: Any] = ["access_token": access, "refresh_token": refresh, "token_type": "Bearer"]
        creds["id_token"] = AccountCredentialIdentity.value(src, ["id_token"])
        if let expiry = TokenRefreshService.accessTokenExpiry(from: src) { creds["expiry_date"] = Int64(expiry.timeIntervalSince1970 * 1000) }
        // What the login was granted. The default is what the Gemini CLI and the bundled sign-in both ask for.
        creds["scope"] = AccountCredentialIdentity.value(src, ["scope"]) ?? (src["scopes"] as? [String])?.joined(separator: " ")
            ?? ["cloud-platform", "userinfo.email", "userinfo.profile"].map { "https://www.googleapis.com/auth/" + $0 }.joined(separator: " ")
        return creds
    }

    private func writeGoogleAuth(from src: [String: Any], email: String?) throws {
        guard let creds = Self.geminiCredentials(from: src) else { throw SwitchError.missingLogin }
        let credURL = home.appendingPathComponent(".gemini/oauth_creds.json")
        let accountsURL = home.appendingPathComponent(".gemini/google_accounts.json")
        var accounts = try PrivateFile.readJSON(at: accountsURL) ?? [:]
        let backup = LoginBackup()
        do {
            try backup.keep(credURL)
            try PrivateFile.writeJSON(creds, to: credURL)
            // Update the active-account pointer.
            if let email {
                var old = (accounts["old"] as? [String]) ?? []
                if let previous = nonEmpty(accounts["active"]), !old.contains(previous) { old.append(previous) }
                old.removeAll { $0.lowercased() == email.lowercased() }
                accounts["active"] = email
                accounts["old"] = old
                try backup.keep(accountsURL)
                try PrivateFile.writeJSON(accounts, to: accountsURL)
            }
        } catch {
            backup.restore()
            throw error
        }
        backup.discard()
    }

    /// Inject OAuth into Antigravity IDE `state.vscdb` (same wire format Cockpit uses) and
    /// update Cockpit's `current_account.json` pointer for detection.
    private func writeAntigravityAuth(from src: [String: Any], email: String?) throws -> AntigravitySideStores {
        guard let access = nonEmpty(src["access_token"]) else { throw SwitchError.missingLogin }
        let refresh = nonEmpty(src["refresh_token"])
        let expirySeconds = Int((TokenRefreshService.accessTokenExpiry(from: src) ?? Date().addingTimeInterval(3600)).timeIntervalSince1970)

        let existing = VscdbStore.readString(dbURL: antigravityStateDBURL, key: Self.antigravityOAuthTokenKey)
        let tokenValue = try Self.buildAntigravityOAuthTokenValue(
            accessToken: access,
            refreshToken: refresh,
            expirySeconds: expirySeconds,
            existingValue: existing
        )
        try VscdbStore.writeString(dbURL: antigravityStateDBURL, key: Self.antigravityOAuthTokenKey, value: tokenValue)

        if let email {
            // Only a hint for other tools; the IDE's own login decides which account is active.
            try? PrivateFile.writeJSON(["email": email, "updated_at": Int(Date().timeIntervalSince1970)],
                                       to: home.appendingPathComponent(".antigravity_cockpit/current_account.json"))
        }

        let expiry = Date(timeIntervalSince1970: TimeInterval(expirySeconds))
        let cli = AntigravityCLIToken.apply(
            accessToken: access,
            refreshToken: refresh,
            idToken: nonEmpty(src["id_token"]),
            email: email,
            expiry: expiry
        )
        let acp = AntigravityACPToken.apply(
            client: TokenRefreshService.antigravityACPClient,
            accessToken: access,
            refreshToken: refresh,
            expiry: expiry
        )
        return AntigravitySideStores(cli: cli, acp: acp)
    }

    // MARK: - Antigravity IDE state.vscdb (Cockpit-compatible)

    private static let antigravityOAuthTokenKey = "antigravityUnifiedStateSync.oauthToken"
    private static let antigravityUserStatusKey = "antigravityUnifiedStateSync.userStatus"
    private static let antigravityAuthStateSentinel = "authStateWithContextSentinelKey"
    private static let antigravityOAuthInfoSentinel = "oauthTokenInfoSentinelKey"
    private static let antigravitySignedInStateJSON =
        #"{"state":"signedIn","context":{"project":"","showProjectError":false,"errorMessage":"","ineligibleMessage":"","verificationUrl":"","isGcpTos":false,"browserOpenFailed":false,"appealUrl":"","appealLinkText":""}}"#

    private var antigravityStateDBURL: URL {
        home.appendingPathComponent(
            "Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb"
        )
    }

    /// Build the base64 `antigravityUnifiedStateSync.oauthToken` blob Cockpit/IDE expect.
    /// Preserves other sentinel rows from `existingValue` when present.
    static func buildAntigravityOAuthTokenValue(
        accessToken: String,
        refreshToken: String?,
        expirySeconds: Int,
        existingValue: String?
    ) throws -> String {
        var sentinels = parseAntigravitySentinelMap(existingValue)
        sentinels[antigravityAuthStateSentinel] = antigravitySignedInStateJSON
        sentinels[antigravityOAuthInfoSentinel] = encodeAntigravityOAuthInfoB64(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expirySeconds: expirySeconds
        )
        // Prefer stable order: auth state first, then oauth info, then any extras.
        var ordered: [(String, String)] = []
        if let v = sentinels.removeValue(forKey: antigravityAuthStateSentinel) {
            ordered.append((antigravityAuthStateSentinel, v))
        }
        if let v = sentinels.removeValue(forKey: antigravityOAuthInfoSentinel) {
            ordered.append((antigravityOAuthInfoSentinel, v))
        }
        for key in sentinels.keys.sorted() {
            if let v = sentinels[key] { ordered.append((key, v)) }
        }
        let outer = encodeAntigravitySentinelMap(ordered)
        return outer.base64EncodedString()
    }

    /// Parse access token from an IDE oauthToken value (for tests / diagnostics).
    static func parseAntigravityAccessToken(fromOAuthTokenValue value: String) -> String? {
        let sentinels = parseAntigravitySentinelMap(value)
        guard let infoB64 = sentinels[antigravityOAuthInfoSentinel],
              let infoData = Data(base64Encoded: infoB64)
        else { return nil }
        let fields = protoParseLengthDelimited(infoData)
        return fields.first(where: { $0.field == 1 }).flatMap { String(data: $0.payload, encoding: .utf8) }
    }

    static func parseAntigravityRefreshToken(fromOAuthTokenValue value: String) -> String? {
        parseAntigravitySentinelMap(value)[antigravityOAuthInfoSentinel].flatMap { Data(base64Encoded: $0) }
            .flatMap { info in protoParseLengthDelimited(info).first { $0.field == 3 } }
            .flatMap { String(data: $0.payload, encoding: .utf8) }
    }

    static func extractEmailFromAntigravityUserStatus(_ raw: String) -> String? {
        guard let outer = Data(base64Encoded: raw) else {
            return firstEmail(in: raw)
        }
        if let email = firstEmail(in: String(data: outer, encoding: .utf8) ?? "") {
            return email
        }
        // Nested base64 blobs inside the protobuf often hold name/email.
        let ascii = String(decoding: outer, as: UTF8.self)
        let pattern = try? NSRegularExpression(pattern: "[A-Za-z0-9+/=]{24,}")
        let range = NSRange(ascii.startIndex..., in: ascii)
        let matches = pattern?.matches(in: ascii, range: range) ?? []
        for match in matches {
            guard let r = Range(match.range, in: ascii) else { continue }
            let chunk = String(ascii[r])
            guard let decoded = Data(base64Encoded: chunk) else { continue }
            if let email = firstEmail(in: String(data: decoded, encoding: .utf8) ?? "") {
                return email
            }
            // Email may sit as a raw length-prefixed string without being UTF-8-clean overall.
            if let email = firstEmail(in: String(decoding: decoded, as: UTF8.self)) {
                return email
            }
        }
        return firstEmail(in: String(decoding: outer, as: UTF8.self))
    }

    private static func firstEmail(in text: String) -> String? {
        let pattern = try? NSRegularExpression(
            pattern: #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#,
            options: [.caseInsensitive]
        )
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern?.firstMatch(in: text, range: range),
              let r = Range(match.range, in: text)
        else { return nil }
        return String(text[r])
    }

    private static func parseAntigravitySentinelMap(_ value: String?) -> [String: String] {
        guard let value,
              let outer = Data(base64Encoded: value)
        else { return [:] }
        var result: [String: String] = [:]
        // Top-level: repeated field 1 messages { field1: key, field2: { field1: value } }
        for entry in protoParseLengthDelimited(outer) where entry.field == 1 {
            let inner = protoParseLengthDelimited(entry.payload)
            guard let keyData = inner.first(where: { $0.field == 1 })?.payload,
                  let key = String(data: keyData, encoding: .utf8)
            else { continue }
            guard let valueMsg = inner.first(where: { $0.field == 2 })?.payload else { continue }
            let valueFields = protoParseLengthDelimited(valueMsg)
            if let valData = valueFields.first(where: { $0.field == 1 })?.payload,
               let val = String(data: valData, encoding: .utf8)
            {
                result[key] = val
            }
        }
        return result
    }

    private static func encodeAntigravitySentinelMap(_ entries: [(String, String)]) -> Data {
        var out = Data()
        for (key, value) in entries {
            let valueMsg = protoEncodeString(field: 1, string: value)
            var entry = Data()
            entry.append(protoEncodeString(field: 1, string: key))
            entry.append(protoEncodeBytes(field: 2, bytes: valueMsg))
            out.append(protoEncodeBytes(field: 1, bytes: entry))
        }
        return out
    }

    private static func encodeAntigravityOAuthInfoB64(
        accessToken: String,
        refreshToken: String?,
        expirySeconds: Int
    ) -> String {
        var token = Data()
        token.append(protoEncodeString(field: 1, string: accessToken))
        token.append(protoEncodeString(field: 2, string: "Bearer"))
        if let refreshToken, !refreshToken.isEmpty {
            token.append(protoEncodeString(field: 3, string: refreshToken))
        }
        // google.protobuf.Timestamp-like: field 4 message { field 1: seconds }
        let ts = protoEncodeVarintField(field: 1, value: UInt64(expirySeconds))
        token.append(protoEncodeBytes(field: 4, bytes: ts))
        return token.base64EncodedString()
    }

    // MARK: Minimal protobuf (length-delimited + varint only)

    private struct ProtoField {
        let field: Int
        let payload: Data
    }

    private static func protoParseLengthDelimited(_ data: Data) -> [ProtoField] {
        var fields: [ProtoField] = []
        var i = data.startIndex
        while i < data.endIndex {
            guard let (key, keyEnd) = protoReadVarint(data, at: i) else { break }
            i = keyEnd
            let field = Int(key >> 3)
            let wire = Int(key & 0x7)
            guard field > 0, field < 1000 else { break }
            if wire == 0 {
                guard let (_, valEnd) = protoReadVarint(data, at: i) else { break }
                i = valEnd
            } else if wire == 2 {
                guard let (len, lenEnd) = protoReadVarint(data, at: i) else { break }
                i = lenEnd
                let length = Int(len)
                guard length >= 0, data.distance(from: i, to: data.endIndex) >= length else { break }
                let end = data.index(i, offsetBy: length)
                fields.append(ProtoField(field: field, payload: data[i..<end]))
                i = end
            } else if wire == 1 {
                guard data.distance(from: i, to: data.endIndex) >= 8 else { break }
                i = data.index(i, offsetBy: 8)
            } else if wire == 5 {
                guard data.distance(from: i, to: data.endIndex) >= 4 else { break }
                i = data.index(i, offsetBy: 4)
            } else {
                break
            }
        }
        return fields
    }

    private static func protoReadVarint(_ data: Data, at start: Data.Index) -> (UInt64, Data.Index)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var i = start
        while i < data.endIndex {
            let byte = data[i]
            i = data.index(after: i)
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                return (result, i)
            }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    private static func protoEncodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v > 0x7F {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v & 0x7F))
        return out
    }

    private static func protoEncodeVarintField(field: Int, value: UInt64) -> Data {
        var out = protoEncodeVarint(UInt64(field << 3))
        out.append(protoEncodeVarint(value))
        return out
    }

    private static func protoEncodeBytes(field: Int, bytes: Data) -> Data {
        var out = protoEncodeVarint(UInt64((field << 3) | 2))
        out.append(protoEncodeVarint(UInt64(bytes.count)))
        out.append(bytes)
        return out
    }

    private static func protoEncodeString(field: Int, string: String) -> Data {
        protoEncodeBytes(field: field, bytes: Data(string.utf8))
    }

    // MARK: - IO helpers

    private func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }

    private func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    enum SwitchError: LocalizedError {
        case missingLogin
        case resolveFailed(String)
        var errorDescription: String? {
            switch self {
            case .missingLogin: return "This account has no complete saved login. Sign in to it again."
            case .resolveFailed(let message): return message
            }
        }
    }

    // MARK: - JWT helpers (OpenAI)

    static func decodeJWT(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 { payload += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }

    static func openAIAccountID(from claims: [String: Any]?) -> String? {
        guard let claims else { return nil }
        if let auth = claims["https://api.openai.com/auth"] as? [String: Any] {
            if let id = auth["chatgpt_account_id"] as? String, !id.isEmpty { return id }
            if let id = auth["account_id"] as? String, !id.isEmpty { return id }
        }
        return nil
    }

    static func openAIEmail(from claims: [String: Any]?) -> String? {
        guard let claims else { return nil }
        if let email = claims["email"] as? String, !email.isEmpty { return email }
        if let profile = claims["https://api.openai.com/profile"] as? [String: Any],
           let email = profile["email"] as? String, !email.isEmpty
        {
            return email
        }
        return nil
    }

    static func openAIPlan(from claims: [String: Any]?) -> String? {
        guard let claims,
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let plan = auth["chatgpt_plan_type"] as? String, !plan.isEmpty
        else { return nil }
        return plan
    }

    private static func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }
}

private extension String {
    var nilIfEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
