import Foundation

/// Sends a tiny "dummy" request so a provider's rolling 5-hour quota window
/// starts / advances on demand (Codex/ChatGPT, Claude, Antigravity, etc.).
enum QuotaWakeService {
    enum WakeResult: Equatable {
        case success(message: String)
        case failure(message: String)
    }

    /// Providers that have a rolling ~5-hour / session quota we can wake.
    /// Others (Copilot, Grok, Kiro, Z.AI, …) must not show a Wake button at all.
    static func supportsWake(_ type: ServiceType) -> Bool {
        switch type {
        case .codex, .claude, .antigravity, .gemini:
            return true
        default:
            return false
        }
    }

    /// Whether the Wake control should appear for this account right now.
    /// Hidden unless the provider supports 5h wake *and* (when usage is known)
    /// a session/5h window is actually present.
    static func shouldShowWake(for type: ServiceType, usage: ProviderUsageSnapshot?) -> Bool {
        guard supportsWake(type) else { return false }
        guard let usage else { return true } // still loading — show for supported providers
        if usage.isRefreshing, usage.windows.isEmpty, usage.subAccounts.isEmpty {
            return true
        }
        // Loaded usage with no session window → hide the button.
        if usage.windows.isEmpty, usage.subAccounts.isEmpty, usage.errorMessage != nil {
            return false
        }
        return hasSessionOrFiveHourWindow(usage)
    }

    static func hasSessionOrFiveHourWindow(_ usage: ProviderUsageSnapshot) -> Bool {
        let windows = usage.windows + usage.subAccounts.flatMap(\.windows)
        guard !windows.isEmpty else {
            // Supported provider, no window payload yet — keep available.
            return true
        }
        return windows.contains { isSessionOrFiveHourWindow($0) }
    }

    static func isSessionOrFiveHourWindow(_ window: RateWindow) -> Bool {
        if let minutes = window.windowMinutes, minutes > 0, minutes <= 360 {
            return true
        }
        let label = (window.label ?? window.displayTitle).lowercased()
        return label.contains("5h")
            || label.contains("5-hour")
            || label.contains("five")
            || label.contains("session")
    }

    typealias Send = (URLRequest) async throws -> (Data, URLResponse)

    /// Only ever calls the provider with this account's own login. The local proxy picks an account
    /// itself, so a request through it could spend somebody else's quota and look like a success.
    /// `proxyPort` is unused and stays until its last caller is gone.
    static func wake(account: AuthAccount, proxyPort: Int = 8317) async -> WakeResult {
        // Refresh first so the request goes out with a live access token.
        _ = await TokenRefreshService.refreshAccountFile(account.filePath)
        guard let payload = NativeUsageFetcher.readAuthPayload(at: account.filePath) else {
            return .failure(message: "The saved login for \(account.baseDisplayName) could not be read. Sign in again in Settings.")
        }
        return await wake(type: account.type, name: account.baseDisplayName, payload: TokenRefreshService.flattenedAuth(payload)) {
            try await AppHTTP.session.data(for: $0)
        }
    }

    static func wake(type: ServiceType, name: String, payload: [String: Any], send: Send) async -> WakeResult {
        guard supportsWake(type) else {
            return .failure(message: "\(type.displayName) has no 5-hour window to start.")
        }
        guard let accessToken = stringValue(payload, keys: ["access_token"]) else {
            return .failure(message: message(for: .signInNeeded, type: type, name: name))
        }
        var outcome = Outcome.refused
        requests: for group in requests(type: type, accessToken: accessToken, payload: payload) {
            for request in group {
                outcome = await attempt(request, send: send)
                switch outcome {
                case .engaged, .limited, .signInNeeded: break requests
                case .modelRefused: continue requests
                case .refused, .unreachable: continue // the next host may still answer
                }
            }
            // Another model does not help when the provider is down or unreachable.
            break
        }
        let text = message(for: outcome, type: type, name: name)
        return outcome == .engaged ? .success(message: text) : .failure(message: text)
    }

    // MARK: - Answers

    enum Outcome: Equatable {
        case engaged
        /// Out of quota. The request was not served, so no window started.
        case limited(resetsIn: TimeInterval?)
        case signInNeeded
        /// The account cannot use this model; another one may work.
        case modelRefused
        case refused
        case unreachable
    }

    private static func attempt(_ request: URLRequest, send: Send) async -> Outcome {
        guard let (data, response) = try? await send(request), let http = response as? HTTPURLResponse else {
            return .unreachable
        }
        let result = outcome(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        if result != .engaged {
            NSLog("[Wake] %@ answered HTTP %d", request.url?.host ?? "Provider", http.statusCode)
        }
        return result
    }

    static func outcome(status: Int, body: Data, retryAfter: String? = nil) -> Outcome {
        switch status {
        case 200...299:
            // Codex answers 200 and reports the refusal inside its event stream.
            guard let failure = failedEvent(in: body) else { return .engaged }
            let error = failure["error"] as? [String: Any]
            let code = (error?["code"] as? String) ?? ""
            return code.contains("limit") ? .limited(resetsIn: resetSeconds(failure)) : .refused
        case 429:
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            return .limited(resetsIn: resetSeconds(json) ?? retryAfter.flatMap(TimeInterval.init))
        case 401, 403:
            return .signInNeeded
        case 400, 404:
            return .modelRefused
        default:
            return .refused
        }
    }

    /// The `response` of a `response.failed` event, or the event itself for a bare `error` event.
    private static func failedEvent(in body: Data) -> [String: Any]? {
        for line in String(decoding: body, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "response.failed": return event["response"] as? [String: Any] ?? event
            case "error": return event["error"] is [String: Any] ? event : ["error": event]
            default: continue
            }
        }
        return nil
    }

    private static func resetSeconds(_ json: [String: Any]) -> TimeInterval? {
        let nested = json["error"] as? [String: Any]
        guard let value = (json["resets_in_seconds"] ?? nested?["resets_in_seconds"]) as? NSNumber,
              value.doubleValue > 0 else { return nil }
        return value.doubleValue
    }

    static func message(for outcome: Outcome, type: ServiceType, name: String) -> String {
        let provider = type.displayName
        switch outcome {
        case .engaged:
            return "\(provider) answered, so the 5-hour window for \(name) is running."
        case .limited(let seconds):
            let reset = seconds.map { " It resets in about \(roughDuration($0))." } ?? ""
            return "\(provider) did not start a new window: \(name) is at its limit.\(reset)"
        case .signInNeeded:
            return "\(provider) refused the login for \(name). Sign in again in Settings."
        case .modelRefused, .refused:
            return "\(provider) did not accept the request for \(name). Try again later."
        case .unreachable:
            return "Could not reach \(provider). Check your connection and try again."
        }
    }

    private static func roughDuration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        if minutes < 60 { return "\(minutes)m" }
        let hours = Int((Double(minutes) / 60).rounded())
        return hours < 48 ? "\(hours)h" : "\(Int((Double(hours) / 24).rounded()))d"
    }

    // MARK: - Requests

    /// The ChatGPT backend rejects most catalog names for a signed-in account.
    private static let codexModels = ["gpt-5.5", "gpt-5.6-luna", "codex-auto-review"]
    private static let claudeModels = ["claude-haiku-5-5", "claude-haiku-4-5"]
    private static let cloudCodeModels = ["gemini-3-flash", "gemini-3.1-flash-lite"]
    private static let cloudCodeHosts = ["https://daily-cloudcode-pa.googleapis.com", "https://cloudcode-pa.googleapis.com"]

    /// One group per model, cheapest first; inside a group, the same request to each host.
    private static func requests(type: ServiceType, accessToken: String, payload: [String: Any]) -> [[URLRequest]] {
        switch type {
        case .codex:
            let accountID = stringValue(payload, keys: ["account_id"]) ?? chatgptAccountIDFromJWT(accessToken)
            return codexModels.map { [codexRequest(accessToken: accessToken, accountID: accountID, model: $0)] }
        case .claude:
            return claudeModels.map { [claudeRequest(accessToken: accessToken, model: $0)] }
        case .antigravity, .gemini:
            let projectID = stringValue(payload, keys: ["project_id"])
            return cloudCodeModels.map { model in
                cloudCodeHosts.map { cloudCodeRequest(host: $0, accessToken: accessToken, projectID: projectID, model: model) }
            }
        default:
            return []
        }
    }

    private static func post(_ url: String, accessToken: String, timeout: TimeInterval, headers: [String: String], body: [String: Any]) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// `stream` must be true and `input` must be a list, or the backend answers 400.
    private static func codexRequest(accessToken: String, accountID: String?, model: String) -> URLRequest {
        var headers = [
            "Accept": "text/event-stream",
            "User-Agent": "codex_cli_rs",
            "originator": "codex_cli_rs",
        ]
        headers["ChatGPT-Account-Id"] = accountID
        return post("https://chatgpt.com/backend-api/codex/responses", accessToken: accessToken, timeout: 45, headers: headers, body: [
            "model": model,
            "instructions": "",
            "input": [[
                "type": "message",
                "role": "user",
                "content": [["type": "input_text", "text": "Reply with the single word OK."]],
            ] as [String: Any]],
            "store": false,
            "stream": true,
        ])
    }

    private static func claudeRequest(accessToken: String, model: String) -> URLRequest {
        post("https://api.anthropic.com/v1/messages", accessToken: accessToken, timeout: 45, headers: [
            "anthropic-version": "2023-06-01",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "claude-code/2.1.0",
        ], body: [
            "model": model,
            "max_tokens": 1,
            "messages": [["role": "user", "content": "ping"]],
        ])
    }

    private static func cloudCodeRequest(host: String, accessToken: String, projectID: String?, model: String) -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            "request": ["contents": [["role": "user", "parts": [["text": "Reply with the single word OK."]]] as [String: Any]]],
        ]
        body["project"] = projectID
        return post("\(host)/v1internal:generateContent", accessToken: accessToken, timeout: 30, headers: [
            "User-Agent": NativeUsageFetcher.cloudCodeUserAgent,
            "X-Goog-Api-Client": "gl-node/22.21.1",
        ], body: body)
    }

    private static func chatgptAccountIDFromJWT(_ token: String?) -> String? {
        guard let token, !token.isEmpty else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 {
            payload += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = json["https://api.openai.com/auth"] as? [String: Any]
        else { return nil }
        return (auth["chatgpt_account_id"] as? String) ?? (auth["account_id"] as? String)
    }

    private static func stringValue(_ json: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = json[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}
