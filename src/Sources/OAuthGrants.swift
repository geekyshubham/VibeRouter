import Foundation

/// The refresh request of each provider, and what its answer means for the account.
extension TokenRefreshService {
    enum OAuthGrantResult {
        case success([String: Any])
        /// OpenAI saw a previously rotated RT. The family may already be revoked — do not try older copies.
        case reuseRevoked
        /// The provider will never accept this token again.
        case refused(Refusal)
        /// Nothing is known about the login: no connection, a busy server, or a retry too soon.
        case failed
    }

    /// Why only signing in again helps. The texts are shown to the user.
    enum Refusal: String, CaseIterable {
        case signedOut = "This sign-in has ended. Sign in to this account again."
        case accountClosed = "This account has been turned off by its provider. Sign in with another account."
        case workspaceClosed = "This workspace is no longer active. Sign in with another workspace."
        var reason: String { rawValue }
    }

    /// Nil unless the answer is final. Busy servers, rate limits and errors about VibeRouter's own
    /// request must never look like a lost login.
    static func refusal(kind: String, status: Int, body: [String: Any]?) -> Refusal? {
        guard (200...299).contains(status) || (400...403).contains(status) else { return nil }
        var codes: [String] = []
        func collect(_ object: [String: Any]) {
            for key in ["error", "code", "error_code", "__type", "type", "detail"] {
                if let text = object[key] as? String { codes.append(text.lowercased()) }
                else if let nested = object[key] as? [String: Any] { collect(nested) }
            }
        }
        if let body { collect(body) }
        func has(_ names: String...) -> Bool { codes.contains { code in names.contains { code.contains($0) } } }
        if has("deactivated_workspace", "workspace_deactivated") { return .workspaceClosed }
        if has("account_deactivated", "user_deactivated", "account_disabled") { return .accountClosed }
        if has("invalid_grant", "invalidgrant", "refresh_token_reused", "refresh_token_expired", "refresh_token_invalidated",
               "refresh_token_revoked", "token_revoked", "invalid_refresh_token") { return .signedOut }
        // Kiro's own sign-in answers a dead login with a bare 401. An AWS client registration ends
        // after about 90 days and takes its login with it.
        if kind == "kiro", status == 401 || has("invalid_client", "invalidclient", "expiredtoken") { return .signedOut }
        if kind == "cursor", body?["shouldLogout"] as? Bool == true { return .signedOut }
        return nil
    }

    // MARK: - Requests

    private enum Reply {
        case answer(status: Int, json: [String: Any]?, retryAfter: String?)
        case noSuchHost
        case noAnswer
    }

    /// `payload` is a flattened account with a refresh token.
    static func sendGrant(kind: String, payload: [String: Any]) async -> OAuthGrantResult {
        guard let refresh = refreshToken(from: payload) else { return .failed }
        switch kind {
        case "codex":
            return await exchange(kind, refresh, "https://auth.openai.com/oauth/token",
                                  form: openAIRefreshFields(refreshToken: refresh))
        case "claude":
            // Match the bundled proxy's token endpoint and preserve the grant's scopes.
            return await exchange(kind, refresh, "https://api.anthropic.com/v1/oauth/token",
                                  json: ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": anthropicClientID],
                                  headers: ["User-Agent": "claude-code/2.1.271"])
        case "antigravity", "gemini":
            let client = googleClient(for: payload, kind: kind)
            return await exchange(kind, refresh, "https://oauth2.googleapis.com/token", form: [
                "client_id": client.id, "client_secret": client.secret,
                "grant_type": "refresh_token", "refresh_token": refresh,
            ])
        case "xai", "grok":
            return await exchange(kind, refresh, xAITokenEndpoints, form: [
                "grant_type": "refresh_token", "refresh_token": refresh, "client_id": xAIClientID(from: payload),
            ])
        case "kimi":
            return await exchange(kind, refresh, "https://auth.kimi.com/api/oauth/token", form: [
                "client_id": kimiClientID, "grant_type": "refresh_token", "refresh_token": refresh,
            ])
        case "cursor":
            return await exchange(kind, refresh, "https://api2.cursor.sh/oauth/token", json: [
                "grant_type": "refresh_token", "client_id": cursorClientID, "refresh_token": refresh,
            ])
        case "kiro":
            if KiroAWSAuth.isAWSSession(payload) {
                guard let request = KiroAWSAuth.refreshRequest(payload) else { return .failed }
                return await exchange(kind, refresh, request.url, json: request.body)
            }
            let region = AccountCredentialIdentity.value(payload, ["region"]) ?? "us-east-1"
            return await exchange(kind, refresh, ["https://prod.\(region).auth.desktop.kiro.dev/refreshToken",
                                                  "https://prod.us-east-1.auth.desktop.kiro.dev/refreshToken"],
                                  json: ["refreshToken": refresh])
        default:
            return .failed
        }
    }

    private static func exchange(_ kind: String, _ refresh: String, _ url: String, form: [String: String]? = nil,
                                 json: [String: Any]? = nil, headers: [String: String] = [:]) async -> OAuthGrantResult {
        await exchange(kind, refresh, [url], form: form, json: json, headers: headers)
    }

    /// A second address is tried only when the first one does not serve this request at all.
    /// After any other failure the token may already be used up, and sending it again ends the login.
    private static func exchange(_ kind: String, _ refresh: String, _ urls: [String], form: [String: String]? = nil,
                                 json: [String: Any]? = nil, headers: [String: String] = [:]) async -> OAuthGrantResult {
        for url in urls {
            switch await post(url, form: form, json: json, headers: headers) {
            case .noSuchHost: continue
            case .noAnswer: return .failed
            case .answer(let status, let body, let retryAfter):
                if let refusal = refusal(kind: kind, status: status, body: body) {
                    NSLog("[TokenRefresh] %@ no longer accepts this login (HTTP %d)", kind, status)
                    let reused = String(describing: body ?? [:]).lowercased().contains("refresh_token_reused")
                    return kind == "codex" && reused ? .reuseRevoked : .refused(refusal)
                }
                if status == 403 || status == 404 { continue }
                if (200...299).contains(status), let body, body["error"] == nil,
                   AccountCredentialIdentity.value(body, ["access_token", "accessToken"]) != nil { return .success(body) }
                NSLog("[TokenRefresh] %@ renewal failed (HTTP %d)", kind, status)
                let now = Date()
                let delay = max(kind == "claude" ? 5 * 60 : 60, ClaudeUsagePoller.retryDelay(retryAfter, now: now))
                if status == 429 || kind == "claude" {
                    await OAuthRefreshFlight.shared.block(token: kind + ":" + refresh, until: now.addingTimeInterval(delay))
                }
                return .failed
            }
        }
        return .failed
    }

    private static func post(_ url: String, form: [String: String]?, json: [String: Any]?, headers: [String: String]) async -> Reply {
        guard let endpoint = URL(string: url) else { return .noSuchHost }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let form {
            request.httpBody = formBody(form)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else {
            request.httpBody = try? JSONSerialization.data(withJSONObject: json ?? [:])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, response) = try await AppHTTP.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .noAnswer }
            return .answer(status: http.statusCode, json: (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                           retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        } catch let error as URLError where error.code == .cannotFindHost {
            return .noSuchHost
        } catch {
            return .noAnswer
        }
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        // `+` is legal in a query but means a space in a form, and refresh tokens may contain it.
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
        return Data(pairs.joined(separator: "&").utf8)
    }

    // MARK: - One exchange per token

    typealias GrantSender = @Sendable (_ kind: String, _ payload: [String: Any]) async -> OAuthGrantResult

    /// Exchange a refresh token at most once, ever. A replacement that never reached its account
    /// file is handed out again instead of asking the provider. Call `AccountRenewal.saved` once it is stored.
    static func grant(kind: String, payload: [String: Any], send: @escaping GrantSender = { await sendGrant(kind: $0, payload: $1) }) async -> OAuthGrantResult {
        guard let refresh = refreshToken(from: payload) else { return .failed }
        return await OAuthRefreshFlight.shared.run(token: kind + ":" + refresh) {
            if let unsaved = AccountRenewal.unsaved(kind: kind, token: refresh) { return .success(unsaved) }
            if AccountRenewal.isConsumed(kind: kind, token: refresh) { return .refused(.signedOut) }
            let result = await send(kind, payload)
            switch result {
            case .success(var json):
                json[AccountRenewal.receivedAtKey] = isoString(Date())
                // Google keeps the refresh token; everyone else replaces it.
                if let replacement = refreshToken(from: json), replacement != refresh {
                    AccountRenewal.consume(kind: kind, token: refresh, replacement: json)
                }
                return .success(json)
            case .reuseRevoked, .refused:
                AccountRenewal.consume(kind: kind, token: refresh)
                return result
            case .failed:
                return result
            }
        }
    }

    // MARK: - Applying an answer

    /// The account with the renewed tokens, or nil when the answer holds none.
    static func applyGrant(_ json: [String: Any], kind: String, to payload: [String: Any]) -> [String: Any]? {
        func text(_ keys: String...) -> String? { AccountCredentialIdentity.value(json, keys) }
        guard let access = text("access_token", "accessToken") else { return nil }
        var updated = payload
        updated["access_token"] = access
        updated["refresh_token"] = text("refresh_token", "refreshToken") ?? refreshToken(from: payload)
        if let idToken = text("id_token", "idToken") { updated["id_token"] = idToken }
        // The answer may have waited on disk, so its lifetime counts from when it arrived.
        let received = parseDateAny(json[AccountRenewal.receivedAtKey]) ?? Date()
        let lifetime = ((json["expires_in"] ?? json["expiresIn"]) as? NSNumber)?.doubleValue
            ?? text("expires_in", "expiresIn").flatMap(Double.init)
        let expiry = parseDateAny(json["expires_at"] ?? json["expiresAt"])
            ?? lifetime.map(received.addingTimeInterval)
            ?? accessTokenExpiry(from: ["access_token": access])
            ?? received.addingTimeInterval(3600)
        updated["expires_in"] = Int(expiry.timeIntervalSince(received).rounded())
        updated["expired"] = isoString(expiry)
        updated["expires_at"] = isoString(expiry)
        updated["last_refresh"] = isoString(received)
        switch kind {
        case "claude":
            updated.merge(claudeIdentity(from: json)) { _, fromLogin in fromLogin }
            if let scope = text("scope") {
                var session = payload[ClaudeAccountIdentity.sessionKey] as? [String: Any] ?? [:]
                session["scopes"] = scope.split(separator: " ").map(String.init)
                updated[ClaudeAccountIdentity.sessionKey] = session
            }
        case "xai", "grok":
            let client = xAIClientID(from: payload)
            updated["oidc_client_id"] = client
            updated["client_id"] = client
            updated["key"] = access
        case "kiro", "cursor":
            updated["accessToken"] = access
            updated["refreshToken"] = updated["refresh_token"]
            if kind == "kiro" {
                if let arn = text("profileArn", "profile_arn") { updated["profile_arn"] = arn }
                if KiroAWSAuth.isAWSSession(payload) {
                    updated["auth_method"] = AccountCredentialIdentity.value(payload, ["auth_method", "authMethod"]) ?? "idc"
                    updated["provider"] = AccountCredentialIdentity.value(payload, ["provider"]) ?? "AWS"
                }
            }
        default: break
        }
        return updated
    }

    /// Anthropic names the account and organisation in every token answer.
    static func claudeIdentity(from json: [String: Any]) -> [String: Any] {
        var identity: [String: Any] = [:]
        let account = json["account"] as? [String: Any] ?? [:], organization = json["organization"] as? [String: Any] ?? [:]
        identity["email"] = AccountCredentialIdentity.value(account, ["email_address", "email"])
        identity[ClaudeAccountIdentity.accountKey] = AccountCredentialIdentity.value(account, ["uuid"])
        identity[ClaudeAccountIdentity.organizationKey] = AccountCredentialIdentity.value(organization, ["uuid"])
        return identity
    }

    // MARK: - Google clients

    /// Google renews a login only for the app that created it. Gemini sign-ins record that app;
    /// logins copied from the Gemini CLI are always the CLI's own.
    static func googleClient(for payload: [String: Any], kind: String) -> AntigravityACPToken.OAuthClient {
        let flat = flattenedAuth(payload)
        if let id = AccountCredentialIdentity.value(flat, ["client_id"]),
           let secret = AccountCredentialIdentity.value(flat, ["client_secret"]) { return .init(id: id, secret: secret) }
        return kind == "gemini" ? geminiCLIClient : antigravityACPClient
    }
}
