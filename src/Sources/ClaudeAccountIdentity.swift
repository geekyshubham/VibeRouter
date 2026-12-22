import Foundation

/// Who a Claude login belongs to, taken from the login itself.
///
/// One address can belong to several organisations, and each is a separate account with its own
/// limits. Claude's tokens do not say whose they are, so the account and organisation IDs come from
/// the login response, from Claude Code's Keychain item, or from Anthropic's profile endpoint.
enum ClaudeAccountIdentity {
    static let accountKey = "account_uuid"
    static let organizationKey = "organization_uuid"
    /// Claude Code's own session object without its tokens: scopes, plan and anything added later.
    static let sessionKey = "viberouter_claude_oauth"
    /// Claude Code's `oauthAccount` for this login.
    static let oauthAccountKey = "viberouter_claude_account"
    /// The address ~/.claude.json names while nothing proves the session is that account's.
    /// Good enough to leave a login alone, never to copy tokens or to label them.
    static let claimedEmailKey = "viberouter_claimed_email"

    static func organization(_ payload: [String: Any]) -> String? {
        AccountCredentialIdentity.value(payload, [organizationKey, "organizationUuid"])
    }

    /// The same account in the same organisation. A file saved before organisations were recorded
    /// may follow a session only while it has no refresh token of its own, which means that session
    /// already renews it.
    static func isSameLogin(file: [String: Any], native: [String: Any]) -> Bool {
        if AccountCredentialIdentity.sameAccount(file, native) { return true }
        guard AccountCredentialIdentity.mayBeSameAccount(file, native) else { return sharesToken(file, native) }
        return organization(file) == nil && TokenRefreshService.refreshToken(from: file) == nil
            || sharesToken(file, native)
    }

    /// True when Claude Code may hold this account's login, so nobody else should renew it.
    static func mayHold(file: [String: Any], native: [String: Any]) -> Bool {
        if isSameLogin(file: file, native: native) { return true }
        if let claimed = AccountCredentialIdentity.value(native, [claimedEmailKey]) {
            return AccountCredentialIdentity.email(file) == claimed.lowercased()
        }
        return organization(native) == nil && AccountCredentialIdentity.mayBeSameAccount(file, native)
    }

    private static func sharesToken(_ file: [String: Any], _ native: [String: Any]) -> Bool {
        guard !AccountCredentialIdentity.hasConflict(file, native),
              let theirs = TokenRefreshService.refreshToken(from: native) else { return false }
        return theirs == AccountCredentialIdentity.value(file, [TokenRefreshService.parkedRefreshTokenKey])
            || theirs == TokenRefreshService.refreshToken(from: file)
    }

    /// Copy identity details from a session that was just proven to be `file`'s.
    static func adoptDetails(from session: [String: Any], onto file: inout [String: Any]) {
        for key in ["email", accountKey, organizationKey] where AccountCredentialIdentity.value(file, [key]) == nil {
            if let value = AccountCredentialIdentity.value(session, [key]) { file[key] = value }
        }
        for key in [sessionKey, oauthAccountKey] {
            if let value = session[key] as? [String: Any], !value.isEmpty { file[key] = value }
        }
    }

    // MARK: - Naming Claude Code's session

    private static let lock = NSLock()
    /// Profiles by access-token digest, for sessions whose Keychain item names no account.
    private static var known: [String: [String: Any]] = [:]

    static func remember(_ profile: [String: Any], access: String) {
        lock.lock(); defer { lock.unlock() }
        if known.count > 64 { known.removeAll() }
        known[AccountCredentialIdentity.digest(access)] = profile
    }

    /// Add the address to a session read from Claude Code's Keychain item. ~/.claude.json is written
    /// separately from the Keychain, so its address counts only when its IDs match the item's.
    static func named(_ session: [String: Any], by account: [String: Any]?) -> [String: Any] {
        var named = session
        if let access = AccountCredentialIdentity.access(session) {
            lock.lock()
            let profile = known[AccountCredentialIdentity.digest(access)]
            lock.unlock()
            if let profile { adoptDetails(from: profile, onto: &named) }
        }
        guard AccountCredentialIdentity.email(named) == nil || named[oauthAccountKey] == nil, let account else { return named }
        if let user = AccountCredentialIdentity.value(named, [accountKey]) {
            guard user == AccountCredentialIdentity.value(account, [accountKey]) else { return named }
            if let mine = organization(named), mine != organization(account) { return named }
            var details = account
            // The Keychain item is the login; the settings file only describes it.
            if organization(named) == nil { details[organizationKey] = nil; details[oauthAccountKey] = nil }
            adoptDetails(from: details, onto: &named)
        } else if AccountCredentialIdentity.email(named) == nil,
                  let email = AccountCredentialIdentity.value(account, ["email"]) {
            named[claimedEmailKey] = email
        }
        return named
    }

    // MARK: - Asking Anthropic

    typealias ProfileFetch = (_ access: String) async -> [String: Any]?

    static func profile(from data: Data) -> [String: Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = root["account"] as? [String: Any],
              let user = AccountCredentialIdentity.value(account, ["uuid"]),
              let email = AccountCredentialIdentity.value(account, ["email", "email_address"])
        else { return nil }
        let organization = root["organization"] as? [String: Any] ?? [:]
        var described: [String: Any] = ["accountUuid": user, "emailAddress": email]
        for (key, source, from) in [
            ("displayName", "display_name", account), ("fullName", "full_name", account),
            ("organizationUuid", "uuid", organization), ("organizationName", "name", organization),
            ("organizationType", "organization_type", organization), ("billingType", "billing_type", organization),
            ("organizationRateLimitTier", "rate_limit_tier", organization),
            ("hasExtraUsageEnabled", "has_extra_usage_enabled", organization),
        ] {
            if let value = from[source], !(value is NSNull) { described[key] = value }
        }
        var profile: [String: Any] = ["type": "claude", "email": email, accountKey: user, oauthAccountKey: described]
        profile[organizationKey] = AccountCredentialIdentity.value(organization, ["uuid"])
        return profile
    }

    private static func profileRequest(_ access: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!)
        request.timeoutInterval = 15
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        return request
    }

    static func fetchProfile(access: String) async -> [String: Any]? {
        guard let (data, response) = try? await AppHTTP.session.data(for: profileRequest(access)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return profile(from: data)
    }

    /// For callers without async: the sign-in helper's background thread, or a click that asks for a short wait.
    static func fetchProfileBlocking(access: String, waitingUpTo wait: TimeInterval = Thread.isMainThread ? 0 : 20) -> [String: Any]? {
        guard wait > 0 else { return nil }
        let finished = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        AppHTTP.session.dataTask(with: profileRequest(access)) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { result = data.flatMap(profile(from:)) }
            finished.signal()
        }.resume()
        guard finished.wait(timeout: .now() + wait) == .success else { return nil }
        return result
    }

    // MARK: - Accounts saved before organisations were recorded

    private static var nextLookup: [String: Date] = [:]

    private static func mayLookUp(_ access: String, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let id = AccountCredentialIdentity.digest(access)
        guard now >= nextLookup[id] ?? .distantPast else { return false }
        if nextLookup.count > 64 { nextLookup.removeAll() }
        nextLookup[id] = now.addingTimeInterval(10 * 60)
        return true
    }

    /// Record the organisation of every Claude account that lacks one, while its access token still
    /// works. Files that turn out to be one account are merged, keeping the newest login.
    static func identifyFiles(in directory: URL, native: [String: Any]? = nil, now: Date = Date(),
                              fetch: ProfileFetch = ClaudeAccountIdentity.fetchProfile) async {
        if let native, let access = AccountCredentialIdentity.access(native),
           AccountCredentialIdentity.email(native) == nil || organization(native) == nil,
           isLive(native, now: now), mayLookUp(access, now: now), let profile = await fetch(access) {
            remember(profile, access: access)
        }
        for file in claudeFiles(in: directory) {
            guard let stored = NativeUsageFetcher.readAuthPayload(at: file), organization(stored) == nil,
                  let access = AccountCredentialIdentity.access(AccountCredentialIdentity.flattened(stored)),
                  isLive(stored, now: now), mayLookUp(access, now: now), let profile = await fetch(access) else { continue }
            record(profile, access: access, in: file)
        }
        mergeDuplicates(in: directory)
    }

    static func record(_ profile: [String: Any], access: String, in file: URL) {
        guard let stored = NativeUsageFetcher.readAuthPayload(at: file),
              AccountCredentialIdentity.access(AccountCredentialIdentity.flattened(stored)) == access else { return }
        guard !AccountCredentialIdentity.hasConflict(stored, profile) else {
            // An older version could save one account's tokens under another's address.
            NSLog("[ClaudeAccountIdentity] %@ holds a different account's login", file.lastPathComponent)
            AccountHealth.markNeedsSignIn(file.lastPathComponent,
                                          reason: "The saved login belongs to a different account. Sign in to this account again.")
            return
        }
        var updated = stored
        adoptDetails(from: profile, onto: &updated)
        _ = AccountFile.replace(stored, with: updated, at: file)
    }

    static func mergeDuplicates(in directory: URL) {
        var newest: [[String: Any]] = []
        var merged = false
        for file in claudeFiles(in: directory) {
            guard let stored = NativeUsageFetcher.readAuthPayload(at: file), organization(stored) != nil else { continue }
            guard let index = newest.firstIndex(where: { AccountCredentialIdentity.sameAccount($0, stored) }) else {
                newest.append(stored)
                continue
            }
            merged = true
            func issued(_ payload: [String: Any]) -> Date { TokenRefreshService.accessTokenExpiry(from: payload) ?? .distantPast }
            let ordered = issued(stored) > issued(newest[index]) ? (newest[index], stored) : (stored, newest[index])
            newest[index] = ordered.0.merging(ordered.1) { _, recent in recent }
            _ = try? AccountCredentialStore.save(newest[index], in: directory)
        }
        if merged { NSLog("[ClaudeAccountIdentity] Merged copies of the same Claude account") }
    }

    private static func isLive(_ payload: [String: Any], now: Date) -> Bool {
        (TokenRefreshService.accessTokenExpiry(from: payload) ?? .distantFuture) > now
    }

    private static func claudeFiles(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json"
                && (NativeUsageFetcher.readAuthPayload(at: $0)?["type"] as? String)?.lowercased() == "claude" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
