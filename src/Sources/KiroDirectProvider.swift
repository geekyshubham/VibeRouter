import CryptoKit
import Foundation
import SQLite3

/// Serves Kiro-backed models directly, because the bundled proxy has no Kiro
/// executor and upstream CLIProxyAPI does not ship one either.
///
/// Kiro answers on the CodeWhisperer surface with an AWS event stream. This
/// translates the Anthropic Messages API in both directions, so Claude Code can
/// spend a Kiro subscription the same way it spends an Anthropic one.
///
/// Text is relayed incrementally. Tool calls are released only after a complete,
/// validated upstream response, so a truncated stream cannot execute a partial call.
enum KiroDirectProvider {
    static let endpoint = "https://codewhisperer.us-east-1.amazonaws.com/generateAssistantResponse"
    static let modelPrefix = "kiro/"

    struct CatalogModel: Equatable {
        let id: String
        let blurb: String
        var contextWindowTokens: Int? = nil
        var rateMultiplier: Double? = nil
    }

    /// Used when `kiro-cli chat --list-models` is unavailable. Kept in the
    /// same order the CLI prints, so the picker matches Kiro.
    static let fallbackModels: [CatalogModel] = [
        CatalogModel(id: "auto", blurb: "Kiro picks the model"),
        CatalogModel(id: "claude-opus-5.5", blurb: "Claude Opus 5.5"),
        CatalogModel(id: "claude-sonnet-5.5", blurb: "Claude Sonnet 5.5"),
        CatalogModel(id: "claude-opus-5", blurb: "Claude Opus 5"),
        CatalogModel(id: "claude-sonnet-5", blurb: "Claude Sonnet 5"),
        CatalogModel(id: "claude-opus-4.8", blurb: "Claude Opus 4.8"),
        CatalogModel(id: "gpt-5.6-sol", blurb: "GPT 5.6 Sol"),
        CatalogModel(id: "gpt-5.6-terra", blurb: "GPT 5.6 Terra"),
        CatalogModel(id: "gpt-5.6-luna", blurb: "GPT 5.6 Luna"),
        CatalogModel(id: "claude-opus-4.7", blurb: "Claude Opus 4.7"),
        CatalogModel(id: "claude-opus-4.6", blurb: "Claude Opus 4.6"),
        CatalogModel(id: "claude-sonnet-4.6", blurb: "Claude Sonnet 4.6"),
        CatalogModel(id: "claude-opus-4.5", blurb: "Claude Opus 4.5"),
        CatalogModel(id: "claude-sonnet-4.5", blurb: "Claude Sonnet 4.5"),
        CatalogModel(id: "claude-sonnet-4", blurb: "Claude Sonnet 4"),
        CatalogModel(id: "claude-haiku-4.5", blurb: "Claude Haiku 4.5"),
        CatalogModel(id: "deepseek-3.2", blurb: "DeepSeek 3.2"),
        CatalogModel(id: "minimax-m2.5", blurb: "MiniMax M2.5"),
        CatalogModel(id: "minimax-m2.1", blurb: "MiniMax M2.1"),
        CatalogModel(id: "glm-5", blurb: "GLM-5"),
        CatalogModel(id: "qwen3-coder-next", blurb: "Qwen3 Coder Next"),
    ]

    /// Bare IDs the first executor accepted. New models are `kiro/<id>` only,
    /// so a plain `claude-opus-4-8` still belongs to whatever provider serves it.
    private static let legacyBareIDs: Set<String> = [
        "auto", "claude-sonnet-4.5", "claude-sonnet-4", "claude-haiku-4.5",
    ]

    private static let catalogLock = NSLock()
    private static var catalogCache: (at: Date, ttl: TimeInterval, models: [CatalogModel])?

    /// Live `kiro-cli --list-models` when it answers, otherwise `fallbackModels`.
    static func catalog() -> [CatalogModel] {
        catalogLock.lock()
        if let catalogCache, Date().timeIntervalSince(catalogCache.at) < catalogCache.ttl {
            let models = catalogCache.models
            catalogLock.unlock()
            return models
        }
        catalogLock.unlock()
        if let live = fetchCLIModels(), !live.isEmpty {
            storeCatalog(live, ttl: 600)
            return live
        }
        storeCatalog(fallbackModels, ttl: 60)
        return fallbackModels
    }

    static func parseListModelsJSON(_ data: Data) -> [CatalogModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["models"] as? [[String: Any]]
        else { return [] }
        var seen = Set<String>()
        var models: [CatalogModel] = []
        for row in rows {
            guard let id = row["model_id"] as? String ?? row["modelId"] as? String,
                  isSafeModelID(id), seen.insert(id).inserted
            else { continue }
            let blurb = (row["description"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let window = (row["context_window_tokens"] ?? row["contextWindowTokens"]) as? NSNumber
            let multiplier = (row["rate_multiplier"] ?? row["rateMultiplier"]) as? NSNumber
            models.append(CatalogModel(
                id: id,
                blurb: blurb.isEmpty ? id : blurb,
                contextWindowTokens: window.map(\.intValue).flatMap { $0 > 0 ? $0 : nil },
                rateMultiplier: multiplier.map(\.doubleValue)
            ))
        }
        return models
    }

    private static var catalogRefreshInFlight = false

    /// Cache only, even when stale, so a reply never waits on kiro-cli; a stale cache is refreshed in the background.
    static func contextWindowTokens(
        forUpstreamID id: String,
        now: Date = Date(),
        refresh: @escaping () -> Void = { _ = catalog() },
        schedule: (@escaping () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) }
    ) -> Int? {
        catalogLock.lock()
        let cache = catalogCache
        let stale = cache.map { now.timeIntervalSince($0.at) >= $0.ttl } ?? true
        let startRefresh = stale && !catalogRefreshInFlight
        if startRefresh { catalogRefreshInFlight = true }
        catalogLock.unlock()
        if startRefresh {
            schedule {
                refresh()
                catalogLock.lock()
                catalogRefreshInFlight = false
                catalogLock.unlock()
            }
        }
        return cache?.models.first { $0.id == id }?.contextWindowTokens
    }

    /// The last `--list-models` window for `id`, from the cache only, so callers never spawn kiro-cli.
    static func cachedContextWindowTokens(forUpstreamID id: String) -> Int? {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        return catalogCache?.models.first { $0.id == id }?.contextWindowTokens
    }

    static var advertisedModelIDs: [String] { catalog().map { modelPrefix + $0.id } }

    /// Picker title. Claude Code shows this instead of the raw id.
    static func pickerLabel(forUpstreamID id: String) -> String {
        "[VibeRouter] [Kiro] \(prettyModelName(id))"
    }

    static func catalogEntry(for model: CatalogModel) -> [String: Any] {
        [
            "id": modelPrefix + model.id,
            "object": "model",
            "type": "model",
            "owned_by": "kiro",
            "providers": ["kiro"],
            "display_name": pickerLabel(forUpstreamID: model.id),
            "description": "Kiro via VibeRouter — \(model.blurb)",
        ]
    }

    static func isKiroModel(_ model: String) -> Bool {
        upstreamModel(for: model) != nil
    }

    /// Claude Code posts `/v1/messages?beta=true` and `/v1/messages/count_tokens`.
    /// The query string is not part of the route.
    enum HTTPRoute: Equatable {
        case messages
        case countTokens
    }

    static func httpRoute(for path: String) -> HTTPRoute? {
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        if bare.hasSuffix("/v1/messages/count_tokens") { return .countTokens }
        if bare.hasSuffix("/v1/messages") { return .messages }
        return nil
    }

    static func modelName(in body: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: KiroJSON.repaired(body)) as? [String: Any]
        else { return nil }
        return root["model"] as? String
    }

    /// `kiro/claude-opus-5.5` and the original bare Sonnet/Haiku/auto IDs.
    static func upstreamModel(for model: String) -> String? {
        let raw = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix(modelPrefix) {
            let id = String(raw.dropFirst(modelPrefix.count))
            return isSafeModelID(id) ? id : nil
        }
        return legacyBareIDs.contains(raw) ? raw : nil
    }

    static func isSafeModelID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 80, !id.contains("/"), !id.contains(" ") else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_" || scalar == "-"
        }
    }

    private static func prettyModelName(_ id: String) -> String {
        id.split(separator: "-").map { part in
            guard let first = part.first else { return "" }
            if first.isNumber { return String(part) }
            return first.uppercased() + part.dropFirst()
        }.joined(separator: " ")
    }

    static func storeCatalog(_ models: [CatalogModel], ttl: TimeInterval, at date: Date = Date()) {
        catalogLock.lock()
        catalogCache = (date, ttl, models)
        catalogLock.unlock()
    }

    static func resetCatalogForTesting() {
        catalogLock.lock()
        catalogCache = nil
        catalogRefreshInFlight = false
        catalogLock.unlock()
    }

    private static func fetchCLIModels() -> [CatalogModel]? {
        let binary = resolveKiroCLI()
        guard let binary else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["chat", "--list-models", "--format", "json"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do { try proc.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(12)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        proc.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let models = parseListModelsJSON(data)
        return models.isEmpty ? nil : models
    }

    private static func resolveKiroCLI() -> String? {
        KiroCLIUsageProbe.resolveKiroCLI()
    }

    // MARK: - Credentials

    /// Which login paid for a request, so its credits reconcile with that account's limits.
    enum Credential: Equatable {
        case cliSocial
        case cliOIDC
        case authFile(String)

        var ledgerAccount: String {
            switch self {
            case .cliSocial: return "cli-social"
            case .cliOIDC: return "cli-oidc"
            case .authFile(let name): return "auth-file:\(name)"
            }
        }

        var isCLI: Bool {
            switch self {
            case .cliSocial, .cliOIDC: return true
            case .authFile: return false
            }
        }
    }

    /// The kiro-cli social login is the Power subscription. The builder-id file
    /// in ~/.cli-proxy-api can be a different, already-limited account.
    private actor CredentialGate {
        private var candidateLoad: (id: UUID, force: Credential?, task: Task<[KiroAccountPool.Candidate], Never>)?

        func accessToken(forceCLIRefresh: Bool) async -> (token: String, credential: Credential)? {
            await resolveAccessToken(forceCLIRefresh: forceCLIRefresh)
        }

        func candidates(forceRefresh: Credential?) async -> [KiroAccountPool.Candidate] {
            // Share discovery/refresh across concurrent Claude sessions.
            if let candidateLoad {
                let result = await candidateLoad.task.value
                if forceRefresh == nil || forceRefresh == candidateLoad.force { return result }
            }
            let id = UUID()
            let task = Task { await loadAccountCandidates(forceRefresh: forceRefresh) }
            candidateLoad = (id, forceRefresh, task)
            let result = await task.value
            if candidateLoad?.id == id { candidateLoad = nil }
            return result
        }
    }

    private static let credentialGate = CredentialGate()

    static func accessToken(forceCLIRefresh: Bool = false) async -> (token: String, credential: Credential)? {
        // Concurrent Claude sessions must not run competing CLI refreshes.
        await credentialGate.accessToken(forceCLIRefresh: forceCLIRefresh)
    }

    static func accountCandidates(forceRefresh: Credential? = nil) async -> [KiroAccountPool.Candidate] {
        let enabled = UserDefaults.standard.dictionary(forKey: "enabledProviders") as? [String: Bool] ?? [:]
        guard enabled["kiro"] != false else { return [] }
        return await credentialGate.candidates(forceRefresh: forceRefresh)
    }

    /// Discover every enabled credential on each turn, so newly added accounts
    /// join the pool without a restart. Refresh each login through its own source.
    static func loadAccountCandidates(
        forceRefresh: Credential? = nil,
        authDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cli-proxy-api"),
        readSocial: @escaping () -> [String: Any]? = cliSocialPayload,
        readOIDC: @escaping () -> [String: Any]? = cliOIDCPayload,
        refreshCLI: () -> Bool = refreshCLISession,
        refreshFile: (URL) async -> Bool = { await TokenRefreshService.refreshAccountFile($0, force: true) },
        now: Date = Date()
    ) async -> [KiroAccountPool.Candidate] {
        func read(_ file: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        func candidate(_ payload: [String: Any], _ credential: Credential) -> KiroAccountPool.Candidate? {
            guard payload["disabled"] as? Bool != true,
                  let token = usableToken(payload, minimumValidity: 0, now: now) else { return nil }
            return KiroAccountPool.Candidate(
                token: token, credential: credential,
                refreshToken: payload["refresh_token"] as? String ?? payload["refreshToken"] as? String,
                region: payload["region"] as? String ?? "us-east-1",
                profileArn: payload["profile_arn"] as? String ?? payload["profileArn"] as? String
            )
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: authDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("kiro-") }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return a == b ? $0.lastPathComponent < $1.lastPathComponent : a > b
            }
        // A disabled imported copy must not sneak back into the pool via CLI.
        let disabled = files.compactMap { file -> [String: Any]? in
            guard let payload = read(file), payload["disabled"] as? Bool == true else { return nil }
            return payload
        }
        func disabledCLI(_ payload: [String: Any]) -> Bool {
            disabled.contains { record in
                for key in ["access_token", "refresh_token"] {
                    if let value = payload[key] as? String, !value.isEmpty, value == record[key] as? String { return true }
                }
                return false
            }
        }
        var result: [KiroAccountPool.Candidate] = []
        var cliRefreshed = false
        for (credential, reader) in [(Credential.cliSocial, readSocial), (.cliOIDC, readOIDC)] {
            guard var payload = reader(), !disabledCLI(payload) else { continue }
            if forceRefresh == credential || isExpired(payload, minimumValidity: 120, now: now) {
                if !cliRefreshed { _ = refreshCLI(); cliRefreshed = true }
                payload = reader() ?? payload
            }
            if !disabledCLI(payload), let value = candidate(payload, credential) { result.append(value) }
        }
        for file in files {
            guard var payload = read(file), payload["disabled"] as? Bool != true else { continue }
            let credential = Credential.authFile(file.lastPathComponent)
            if forceRefresh == credential || isExpired(payload, minimumValidity: 120, now: now) {
                _ = await refreshFile(file)
                guard let updated = read(file) else { continue }
                payload = updated
            }
            if let value = candidate(payload, credential) { result.append(value) }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.tokenDigest).inserted }
    }

    static func resolveAccessToken(
        forceCLIRefresh: Bool = false,
        readSocialPayload: () -> [String: Any]? = cliSocialPayload,
        readOIDCPayload: () -> [String: Any]? = cliOIDCPayload,
        refreshSocialSession: () -> Bool = refreshCLISession,
        readAuthFileToken: () async -> (token: String, credential: Credential)? = authFileAccessToken,
        now: () -> Date = Date.init
    ) async -> (token: String, credential: Credential)? {
        let payload: [String: Any]
        let credential: Credential
        if let social = readSocialPayload() {
            payload = social
            credential = .cliSocial
        } else if let oidc = readOIDCPayload() {
            payload = oidc
            credential = .cliOIDC
        } else {
            return await readAuthFileToken()
        }
        if !forceCLIRefresh, let token = usableToken(payload, minimumValidity: 120, now: now()) {
            return (token, credential)
        }
        _ = refreshSocialSession()
        // Kiro can leave a still-valid token unchanged inside our early refresh
        // window. Keep that account: another login has different model access.
        // Read again even if the CLI failed; it may have persisted a new token.
        guard let refreshed = credential == .cliSocial ? readSocialPayload() : readOIDCPayload(),
              let token = usableToken(refreshed, minimumValidity: 0, now: now())
        else { return nil }
        return (token, credential)
    }

    private static func usableToken(_ payload: [String: Any], minimumValidity: TimeInterval, now: Date) -> String? {
        guard let token = payload["access_token"] as? String, !token.isEmpty,
              !isExpired(payload, minimumValidity: minimumValidity, now: now)
        else { return nil }
        return token
    }

    private static let accountLock = NSLock()
    private static var userHashByAccount: [String: String] = [:]

    /// GetUsageLimits reports `userInfo.userId`; only a short hash is kept.
    static func rememberUserID(_ userID: String?, forAccount account: String) {
        guard let userID, !userID.isEmpty else { return }
        accountLock.lock()
        userHashByAccount[account] = userHash(userID)
        accountLock.unlock()
    }

    static func userHash(forAccount account: String) -> String? {
        accountLock.lock()
        defer { accountLock.unlock() }
        return userHashByAccount[account]
    }

    static func userHash(_ userID: String) -> String {
        SHA256.hash(data: Data(userID.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Newest non-disabled Kiro auth file, refreshed when the token has expired.
    private static func authFileAccessToken() async -> (token: String, credential: Credential)? {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cli-proxy-api")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        let candidates = files
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("kiro-") }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return l > r
            }

        for file in candidates {
            guard let data = try? Data(contentsOf: file),
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (payload["disabled"] as? Bool) != true
            else { continue }

            let credential = Credential.authFile(file.lastPathComponent)
            if let token = payload["access_token"] as? String, !token.isEmpty, !isExpired(payload) {
                return (token, credential)
            }
            if let refreshed = await KiroAWSAuth.refresh(payload) {
                if let out = try? JSONSerialization.data(withJSONObject: refreshed, options: [.prettyPrinted, .sortedKeys]) {
                    try? out.write(to: file, options: .atomic)
                }
                if let token = refreshed["access_token"] as? String, !token.isEmpty { return (token, credential) }
            }
        }
        return nil
    }

    /// True when a kiro-cli login or an enabled Kiro auth file exists. Checked
    /// without refreshing, so it is cheap enough for config composition.
    static func hasCredentials() -> Bool {
        if cliPayload() != nil { return true }
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cli-proxy-api")
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.contains { file in
            guard file.pathExtension == "json", file.lastPathComponent.hasPrefix("kiro-"),
                  let data = try? Data(contentsOf: file),
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return (payload["disabled"] as? Bool) != true
        }
    }

    static func cliSocialPayload() -> [String: Any]? {
        cliPayload(forKey: "kirocli:social:token")
    }

    static func cliOIDCPayload() -> [String: Any]? {
        // Kiro CLI persists its OIDC token under this spelling ("odic").
        cliPayload(forKey: "kirocli:odic:token")
    }

    static func cliPayload() -> (payload: [String: Any], credential: Credential)? {
        if let payload = cliSocialPayload() { return (payload, .cliSocial) }
        if let payload = cliOIDCPayload() { return (payload, .cliOIDC) }
        return nil
    }

    private static func cliPayload(forKey key: String) -> [String: Any]? {
        KiroCLISession.payload(forKey: key)
    }

    static func cliSocialAccessToken() -> String? {
        guard let payload = cliSocialPayload(),
              let token = payload["access_token"] as? String, !token.isEmpty,
              !isExpired(payload)
        else { return nil }
        return token
    }

    static func cliAccessToken() -> String? {
        guard let session = cliPayload() else { return nil }
        return usableToken(session.payload, minimumValidity: 0, now: Date())
    }

    /// Lets kiro-cli refresh its own social token and write it back. We do not
    /// rotate that refresh token ourselves.
    static func refreshCLISession() -> Bool {
        guard let binary = resolveKiroCLI() else { return false }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["chat", "--list-models", "--format", "json"]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do { try proc.run() } catch { return false }
        let deadline = Date().addingTimeInterval(20)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning { proc.terminate(); return false }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    private static func isExpired(_ payload: [String: Any], minimumValidity: TimeInterval = 120, now: Date = Date()) -> Bool {
        let keys = ["expires_at", "expired"]
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        for key in keys {
            guard let raw = payload[key] as? String else { continue }
            if let date = formatter.date(from: raw) ?? plain.date(from: raw) {
                // Refresh a little early so a long turn cannot expire mid-flight.
                return date.timeIntervalSince(now) <= minimumValidity
            }
        }
        return true
    }

    // MARK: - Anthropic → CodeWhisperer

    struct TranslatedRequest {
        let conversationState: [String: Any]
        let model: String
        var upstreamModel: String = ""
        let stream: Bool
        let systemPrompt: String
        var validationError: String? = nil
        /// Include the full local history so Claude can compact before we trim it.
        var estimatedInputTokens: Int {
            KiroDirectProvider.estimatedInputTokens(conversationState: conversationState, systemPrompt: systemPrompt)
        }
    }

    static let maxRequestBytes = 900_000
    /// Carries `KiroOutputLimit` fields to `postKiro`, which removes them before sending.
    private static let limitsKey = "__limits"

    static func requestPayload(conversationState: [String: Any]) -> [String: Any] {
        var state = conversationState
        let effort = state.removeValue(forKey: "__effort") as? [String: Any]
        let limits = state.removeValue(forKey: limitsKey)
        var payload: [String: Any] = ["conversationState": state]
        if let limits { payload[limitsKey] = limits }
        if let effort, !effort.isEmpty {
            payload["additionalModelRequestFields"] = effort
        }
        return payload
    }

    static func estimatedTokens(payloadBytes: Int) -> Int {
        max(1, payloadBytes / 4)
    }

    /// Count the local conversation, rather than the reduced upstream window.
    static func estimatedInputTokens(conversationState: [String: Any], systemPrompt: String) -> Int {
        // An image costs the model about 1,600 tokens however long its base64 form is.
        let entries = (conversationState["history"] as? [[String: Any]] ?? [])
            + [conversationState["currentMessage"] as? [String: Any] ?? [:]]
        let images = entries.flatMap { ($0["userInputMessage"] as? [String: Any])?["images"] as? [[String: Any]] ?? [] }
        let imageBytes = images.reduce(0) { $0 + (($1["source"] as? [String: Any])?["bytes"] as? String ?? "").utf8.count }
        let bytes = payloadByteCount(requestPayload(conversationState: conversationState)) - imageBytes
        return estimatedTokens(payloadBytes: bytes) + images.count * 1_600
    }

    static func translateRequest(anthropicBody: String) -> TranslatedRequest? {
        guard let root = try? JSONSerialization.jsonObject(with: KiroJSON.repaired(anthropicBody)) as? [String: Any],
              let requestedModel = root["model"] as? String,
              let model = upstreamModel(for: requestedModel),
              let messages = root["messages"] as? [[String: Any]]
        else { return nil }

        let stream = (root["stream"] as? Bool) ?? false
        let systemText = systemPrompt(from: root["system"])
        let choice = toolChoice(from: root["tool_choice"], tools: toolSpecifications(from: root["tools"]))
        let tools = choice.tools

        func imageCount(_ blocks: Any?) -> Int {
            guard let blocks = blocks as? [[String: Any]] else { return 0 }
            return blocks.reduce(0) { $0 + (($1["type"] as? String) == "image" ? 1 : imageCount($1["content"])) }
        }
        let count = messages.reduce(0) { $0 + imageCount($1["content"]) }
        let imageBudget = min(180_000, 450_000 / max(1, count))
        // Only the newest message is refused over an attachment. An older one would
        // otherwise make every later turn of the conversation fail too.
        let newest = messages.lastIndex { $0["role"] as? String == "user" }
        var turns: [Turn] = messages.enumerated().compactMap {
            Turn(message: $1, imageBudget: imageBudget, isNewest: $0 == newest)
        }
        guard !turns.isEmpty else { return nil }
        let validationError = unsupportedSetting(in: root) ?? choice.error ?? turns.compactMap(\.validationError).first

        // Kiro rebuilds the conversation from scratch on every call, so the
        // system prompt rides on the first user turn and stays stable.
        if !systemText.isEmpty, let index = turns.firstIndex(where: { $0.role == "user" }) {
            turns[index].text = systemText + "\n\n" + turns[index].text
        }

        // Kiro validates history strictly: user/assistant must alternate, every
        // toolResult must pair with the toolUse of the assistant right before
        // it, and every tool name used in history must exist in the request's
        // tool list. Claude Code histories can violate all of that after a
        // rewind, compaction, or a mid-session model switch, and Kiro then 400s
        // the call ("unexpected `tool_use_id` found in `tool_result`"), which
        // Claude Code surfaces as the orphaned-tool_result error that only
        // /rewind recovers from. Fold and repair the shape instead.
        let merged = mergedTurns(
            turns.filter { !($0.role == "assistant" && $0.text.isEmpty && $0.toolUses.isEmpty) }
        )
        guard !merged.isEmpty else { return nil }

        let currentIndex = merged.lastIndex(where: { $0.role == "user" }) ?? (merged.count - 1)
        var current = merged[currentIndex]
        if !choice.instruction.isEmpty {
            current.text += (current.text.isEmpty ? "" : "\n\n") + choice.instruction
        }
        var history = repairHistory(Array(merged[..<currentIndex]), currentResults: current.toolResults)

        // The current user turn's results need matching uses in the last
        // history assistant; synthesize any that the history no longer carries.
        if !current.toolResults.isEmpty {
            if var last = history.popLast() {
                let paired = Set(last.toolUses.compactMap { $0["toolUseId"] as? String })
                let missing = current.toolResults.filter {
                    !paired.contains($0["toolUseId"] as? String ?? "")
                }
                if !missing.isEmpty {
                    if last.text.isEmpty { last.text = "Tool calls were made." }
                    last.toolUses += missing.map { syntheticUse(for: $0) }
                }
                history.append(last)
            } else {
                // Nothing precedes the turn, so the results cannot be paired
                // at all; dropping them beats failing the whole request.
                current.toolResults = []
            }
        }

        // Kiro can prune old messages again after receiving our request. If
        // it starts that internal window on a user toolResult, Bedrock rejects
        // the entire turn even though our original history was paired. Keep
        // only the active tool round trip structured; older calls and results
        // remain readable as plain transcript text across any cut point.
        flattenHistoricalTools(&history, keepLastAssistantUses: !current.toolResults.isEmpty)

        // Kiro checks tool names referenced in history against the request's
        // tool list; re-add any the current turn no longer advertises.
        var requestTools = tools
        let historyToolNames = Set(history.flatMap { $0.toolUses.compactMap { $0["name"] as? String } })
        let advertised = Set(requestTools.compactMap {
            ($0["toolSpecification"] as? [String: Any])?["name"] as? String
        })
        for name in historyToolNames.sorted() where !advertised.contains(name) {
            requestTools.append(["toolSpecification": [
                "name": name,
                "description": "Tool",
                "inputSchema": ["json": ["type": "object", "properties": [String: Any]()]],
            ]])
        }

        var conversationState: [String: Any] = [
            "chatTriggerType": "MANUAL",
            "conversationId": UUID().uuidString,
            "currentMessage": ["userInputMessage": userInputMessage(current, model: model, tools: requestTools)],
            "history": history.map { turn in
                turn.role == "user"
                    ? ["userInputMessage": userInputMessage(turn, model: model, tools: [])]
                    : ["assistantResponseMessage": assistantResponseMessage(turn)]
            },
        ]
        let effortFields = modelRequestFields(from: root, model: model)
        if !effortFields.isEmpty {
            conversationState["__effort"] = effortFields
        }
        let limits = KiroOutputLimit.fields(from: root)
        if !limits.isEmpty { conversationState[limitsKey] = limits }

        return TranslatedRequest(
            conversationState: conversationState,
            model: requestedModel,
            upstreamModel: model,
            stream: stream,
            systemPrompt: systemText,
            validationError: validationError
        )
    }

    /// Kiro has no control for these. Saying so beats answering as if they had been applied.
    /// Values that match the default change nothing, so they pass.
    static func unsupportedSetting(in root: [String: Any]) -> String? {
        func differs(_ key: String, from standard: Double) -> Bool {
            (root[key] as? NSNumber).map { $0.doubleValue != standard } ?? false
        }
        let name: String
        if differs("temperature", from: 1) { name = "temperature" }
        else if differs("top_p", from: 1) { name = "top_p" }
        else if root["top_k"] is NSNumber { name = "top_k" }
        else { return nil }
        return "Kiro models do not support the \(name) setting. Remove it in your tool, or choose a model from another provider."
    }

    /// Kiro cannot be forced to call a tool, so the choice is written into the turn and
    /// the tool list is narrowed to what the client allows.
    static func toolChoice(
        from raw: Any?, tools: [[String: Any]]
    ) -> (tools: [[String: Any]], instruction: String, error: String?) {
        guard let choice = raw as? [String: Any], let type = choice["type"] as? String else { return (tools, "", nil) }
        let single = choice["disable_parallel_tool_use"] as? Bool == true && !tools.isEmpty ? "Call at most one tool." : ""
        switch type {
        case "none":
            return ([], "", nil)
        case "any":
            guard !tools.isEmpty else { return (tools, "", "This request requires a tool call but lists no tools.") }
            return (tools, ["You must answer by calling one of the available tools.", single].filter { !$0.isEmpty }.joined(separator: " "), nil)
        case "tool":
            let name = choice["name"] as? String ?? ""
            let match = tools.filter { ($0["toolSpecification"] as? [String: Any])?["name"] as? String == name }
            guard !match.isEmpty else { return (tools, "", "This request requires the tool \"\(name)\" but does not list it.") }
            return (match, ["You must answer by calling the tool \"\(name)\".", single].filter { !$0.isEmpty }.joined(separator: " "), nil)
        default:
            return (tools, single, nil)
        }
    }

    /// Claude Code sends `output_config.effort` (and adaptive thinking) on the
    /// Messages body. Kiro reads that as `additionalModelRequestFields`, and
    /// only some models accept it.
    static func modelRequestFields(from root: [String: Any], model: String) -> [String: Any] {
        guard acceptsEffort(model) else { return [:] }
        var fields: [String: Any] = [:]
        if let output = root["output_config"] as? [String: Any],
           let effort = clampedEffort(output["effort"] as? String, model: model) {
            fields["output_config"] = ["effort": effort]
        }
        if let thinking = root["thinking"] as? [String: Any],
           (thinking["type"] as? String)?.lowercased() == "adaptive" {
            var block: [String: Any] = ["type": "adaptive"]
            if let display = (thinking["display"] as? String)?.lowercased(),
               display == "summarized" || display == "omitted" {
                block["display"] = display
            }
            fields["thinking"] = block
        }
        return fields
    }

    static func acceptsEffort(_ model: String) -> Bool {
        let id = model.lowercased().replacingOccurrences(of: ".", with: "-")
        if id == "auto" || id.contains("haiku") || id.hasPrefix("gpt-")
            || id.hasPrefix("glm") || id.hasPrefix("qwen")
            || id.hasPrefix("deepseek") || id.hasPrefix("minimax") {
            return false
        }
        return id.contains("opus-5") || id.contains("opus-4-8") || id.contains("opus-4-7")
            || id.contains("opus-4-6") || id.contains("sonnet-5") || id.contains("sonnet-4-6")
    }

    /// Opus/Sonnet 4.6 have no `xhigh`; the next step those models accept is `max`.
    static func clampedEffort(_ raw: String?, model: String) -> String? {
        guard var effort = raw?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
              !effort.isEmpty
        else { return nil }
        if effort == "x-high" || effort == "extra-high" || effort == "extrahigh" { effort = "xhigh" }
        let id = model.lowercased().replacingOccurrences(of: ".", with: "-")
        let noXHigh = id.contains("opus-4-6") || id.contains("sonnet-4-6")
        let allowed: Set<String> = noXHigh
            ? ["low", "medium", "high", "max"]
            : ["low", "medium", "high", "xhigh", "max"]
        if allowed.contains(effort) { return effort }
        if effort == "xhigh", allowed.contains("max") { return "max" }
        return nil
    }

    struct Turn {
        var role: String
        var text = ""
        var toolUses: [[String: Any]] = []
        var toolResults: [[String: Any]] = []
        var images: [[String: Any]] = []
        var validationError: String?

        init?(message: [String: Any], imageBudget: Int = 180_000, isNewest: Bool = true) {
            switch message["role"] as? String {
            case "user": role = "user"
            case "assistant": role = "assistant"
            case "system", "developer":
                // Kiro has no system role, so instructions added later ride on a user turn.
                let instruction = KiroDirectProvider.systemPrompt(from: message["content"])
                guard !instruction.isEmpty else { return nil }
                role = "user"
                text = "[System instruction]\n" + instruction
                return
            default: return nil
            }
            if let plain = message["content"] as? String {
                text = plain
                return
            }
            for block in message["content"] as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "text":
                    text += block["text"] as? String ?? ""
                case "image":
                    do { images.append(try KiroImage.translate(block, maxBytes: imageBudget)) }
                    catch { leaveOut("image", error, isNewest) }
                case "document":
                    do { addParagraph(try KiroDocument.text(block)) }
                    catch { leaveOut("document", error, isNewest) }
                case "search_result":
                    addParagraph(KiroDirectProvider.searchResultText(block))
                case "tool_use":
                    if let id = block["id"] as? String, let name = block["name"] as? String {
                        toolUses.append([
                            "toolUseId": id,
                            "name": name,
                            "input": block["input"] as? [String: Any] ?? [:],
                        ])
                    }
                case "tool_result":
                    if let id = block["tool_use_id"] as? String {
                        let result = KiroDirectProvider.toolResult(block["content"], imageBudget: imageBudget)
                        images += result.images
                        let isError = (block["is_error"] as? Bool) ?? false
                        toolResults.append([
                            "toolUseId": id,
                            "status": isError ? "error" : "success",
                            "content": [["text": result.text]],
                        ])
                    }
                default:
                    // An assistant's thinking and server tool blocks only make sense to the
                    // provider that wrote them; its text already carries the outcome.
                    guard role == "user" else { continue }
                    let type = block["type"] as? String ?? "attachment"
                    leaveOut("attachment", KiroDocument.Unreadable("Kiro cannot read this attachment (\(type)). Remove it and send the message again."), isNewest)
                }
            }
        }

        private mutating func addParagraph(_ paragraph: String) {
            text += (text.isEmpty ? "" : "\n\n") + paragraph
        }

        private mutating func leaveOut(_ kind: String, _ error: Error, _ isNewest: Bool) {
            if isNewest { validationError = validationError ?? error.localizedDescription }
            else { addParagraph("[An earlier \(kind) could not be read and was left out.]") }
        }
    }

    /// Fold consecutive same-role turns so the sequence strictly alternates.
    /// Claude Code merges tool results and queued messages into back-to-back
    /// user turns; the previous builder silently dropped the earlier ones.
    static func mergedTurns(_ turns: [Turn]) -> [Turn] {
        var merged: [Turn] = []
        for turn in turns {
            if let last = merged.last, last.role == turn.role {
                let joiner = (!last.text.isEmpty && !turn.text.isEmpty) ? "\n\n" : ""
                merged[merged.count - 1].text += joiner + turn.text
                merged[merged.count - 1].toolUses += turn.toolUses
                merged[merged.count - 1].toolResults += turn.toolResults
                merged[merged.count - 1].images += turn.images
            } else {
                merged.append(turn)
            }
        }
        return merged
    }

    /// Shape a raw turn sequence into history Kiro accepts:
    /// - starts with a plain user turn,
    /// - strictly alternates user/assistant,
    /// - every assistant toolUse is answered by the following user turn,
    /// - every toolResult is covered by the preceding assistant's toolUses.
    /// `currentResults` are the results riding on the current user turn; they
    /// answer the last history assistant's uses.
    static func repairHistory(_ turns: [Turn], currentResults: [[String: Any]] = []) -> [Turn] {
        var entries = mergedTurns(turns)
        // Kiro's history must start with a plain user turn. Drop leading
        // assistant turns; a leading user turn cannot carry toolResults, so
        // strip those — and drop the entry entirely when nothing but the
        // results would remain, since Bedrock rejects whitespace-only turns.
        while !entries.isEmpty {
            if entries[0].role != "user" { entries.removeFirst(); continue }
            if !entries[0].toolResults.isEmpty {
                let keepText = !entries[0].text.isEmpty
                entries[0].toolResults = []
                if !keepText { entries.removeFirst(); continue }
            }
            break
        }
        guard !entries.isEmpty else { return entries }

        // Uses the following user turn never answers make Kiro demand their
        // results; trim each assistant down to what was actually reported.
        // The last entry's results may ride on the current turn instead.
        for index in entries.indices where entries[index].role == "assistant" {
            guard !entries[index].toolUses.isEmpty else { continue }
            let answered = index + 1 < entries.count
                ? Set(entries[index + 1].toolResults.compactMap { $0["toolUseId"] as? String })
                : Set(currentResults.compactMap { $0["toolUseId"] as? String })
            entries[index].toolUses = entries[index].toolUses.filter {
                answered.contains($0["toolUseId"] as? String ?? "")
            }
        }

        // Results whose uses the history no longer carries get a synthetic use
        // on the assistant right before them so the pairing holds.
        for index in entries.indices
        where entries[index].role == "user" && !entries[index].toolResults.isEmpty {
            guard index > 0, entries[index - 1].role == "assistant" else { continue }
            let paired = Set(entries[index - 1].toolUses.compactMap { $0["toolUseId"] as? String })
            let missing = entries[index].toolResults.filter {
                !paired.contains($0["toolUseId"] as? String ?? "")
            }
            guard !missing.isEmpty else { continue }
            if entries[index - 1].text.isEmpty { entries[index - 1].text = "Tool calls were made." }
            entries[index - 1].toolUses += missing.map { syntheticUse(for: $0) }
        }
        return entries
    }

    private static func syntheticUse(for result: [String: Any]) -> [String: Any] {
        ["toolUseId": result["toolUseId"] ?? "", "name": "unknown_tool", "input": [String: Any]()]
    }

    static func flattenHistoricalTools(_ history: inout [Turn], keepLastAssistantUses: Bool) {
        let activeAssistant = keepLastAssistantUses ? history.indices.last : nil
        let names = Dictionary(history.flatMap { $0.toolUses }.compactMap { use -> (String, String)? in
            guard let id = use["toolUseId"] as? String, let name = use["name"] as? String else { return nil }
            return (id, name)
        }, uniquingKeysWith: { first, _ in first })

        for index in history.indices {
            if history[index].role == "assistant" && index != activeAssistant {
                let notes = history[index].toolUses.map { use -> String in
                    let name = use["name"] as? String ?? "tool"
                    let input = use["input"] as? [String: Any] ?? [:]
                    let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
                    let arguments = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    return "[Called \(name): \(arguments)]"
                }
                if !notes.isEmpty {
                    history[index].text = ([history[index].text] + notes)
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                    history[index].toolUses = []
                }
            }
            if history[index].role == "user" && !history[index].toolResults.isEmpty {
                let notes = history[index].toolResults.map { result -> String in
                    let id = result["toolUseId"] as? String ?? ""
                    let name = names[id] ?? "tool"
                    let content = result["content"] as? [[String: Any]] ?? []
                    let output = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    return "[\(name) result: \(output)]"
                }
                history[index].text = ([history[index].text] + notes)
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                history[index].toolResults = []
            }
        }
    }

    private static func shortened(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let head = limit * 3 / 4
        return String(decoding: text.utf8.prefix(head), as: UTF8.self) + "\n[Part of this output omitted]\n"
            + String(decoding: text.utf8.suffix(limit - head), as: UTF8.self)
    }

    /// Text for the model, with images moved out to where Kiro reads them. An attachment that
    /// cannot be read is described instead of refused, because the model can act on that.
    static func toolResult(_ raw: Any?, imageBudget: Int) -> (text: String, images: [[String: Any]]) {
        if let text = raw as? String { return (text, []) }
        guard let blocks = raw as? [[String: Any]] else { return (jsonText(raw), []) }
        var images: [[String: Any]] = []
        let parts = blocks.map { block -> String in
            switch block["type"] as? String {
            case "image":
                do {
                    images.append(try KiroImage.translate(block, maxBytes: imageBudget))
                    return "[Image attached]"
                } catch { return "[Image left out: \(error.localizedDescription)]" }
            case "document":
                do { return try KiroDocument.text(block) }
                catch { return "[Document left out: \(error.localizedDescription)]" }
            case "search_result":
                return searchResultText(block)
            default:
                return block["text"] as? String ?? block["content"] as? String ?? jsonText(block)
            }
        }
        return (parts.joined(separator: "\n"), images)
    }

    static func searchResultText(_ block: [String: Any]) -> String {
        [block["title"] as? String, block["source"] as? String, systemPrompt(from: block["content"])]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func jsonText(_ raw: Any?) -> String {
        guard let raw, JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func userInputMessage(_ turn: Turn, model: String, tools: [[String: Any]]) -> [String: Any] {
        var message: [String: Any] = [
            // An empty content field is rejected; a tool-result-only turn still needs one.
            "content": turn.text.isEmpty ? " " : turn.text,
            "modelId": model,
            "origin": "AI_EDITOR",
        ]
        var context: [String: Any] = [:]
        if !tools.isEmpty { context["tools"] = tools }
        if !turn.toolResults.isEmpty { context["toolResults"] = turn.toolResults }
        if !context.isEmpty { message["userInputMessageContext"] = context }
        if !turn.images.isEmpty { message["images"] = turn.images }
        return message
    }

    private static func assistantResponseMessage(_ turn: Turn) -> [String: Any] {
        var message: [String: Any] = ["content": turn.text]
        if !turn.toolUses.isEmpty { message["toolUses"] = turn.toolUses }
        return message
    }

    static func systemPrompt(from raw: Any?) -> String {
        if let text = raw as? String { return text }
        if let blocks = raw as? [[String: Any]] {
            return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
        }
        return ""
    }

    static func toolSpecifications(from raw: Any?) -> [[String: Any]] {
        guard let tools = raw as? [[String: Any]] else { return [] }
        return tools.compactMap { tool in
            guard let name = tool["name"] as? String else { return nil }
            let schema = tool["input_schema"] as? [String: Any]
                ?? ["type": "object", "properties": [:]]
            return [
                "toolSpecification": [
                    "name": name,
                    "description": (tool["description"] as? String) ?? name,
                    "inputSchema": ["json": schema],
                ],
            ]
        }
    }

    // MARK: - AWS event stream

    struct Frame {
        let eventType: String
        let payload: [String: Any]
    }

    /// Frame layout: 4B total length, 4B header length, 4B prelude CRC, headers,
    /// payload, 4B message CRC. Only `:event-type` and the JSON payload matter here.
    static func decodeFrames(_ data: Data) -> [Frame] {
        var frames: [Frame] = []
        let bytes = [UInt8](data)
        var offset = 0

        func be32(_ index: Int) -> Int {
            guard index + 4 <= bytes.count else { return 0 }
            return (Int(bytes[index]) << 24) | (Int(bytes[index + 1]) << 16)
                | (Int(bytes[index + 2]) << 8) | Int(bytes[index + 3])
        }

        while offset + 16 <= bytes.count {
            let total = be32(offset)
            let headerLength = be32(offset + 4)
            guard total >= 16, headerLength <= total - 16, offset + total <= bytes.count else { break }

            var eventType = ""
            var cursor = offset + 12
            let headerEnd = cursor + headerLength
            while cursor < headerEnd, cursor < bytes.count {
                let nameLength = Int(bytes[cursor])
                cursor += 1
                guard cursor + nameLength <= headerEnd else { break }
                let name = String(decoding: bytes[cursor..<(cursor + nameLength)], as: UTF8.self)
                cursor += nameLength
                guard cursor < headerEnd else { break }
                let valueType = bytes[cursor]
                cursor += 1
                let valueLength: Int
                switch valueType {
                case 0, 1: valueLength = 0
                case 2: valueLength = 1
                case 3: valueLength = 2
                case 4: valueLength = 4
                case 5, 8: valueLength = 8
                case 9: valueLength = 16
                case 6, 7:
                    guard cursor + 2 <= headerEnd else { valueLength = -1; break }
                    valueLength = (Int(bytes[cursor]) << 8) | Int(bytes[cursor + 1])
                    cursor += 2
                default: valueLength = -1
                }
                guard valueLength >= 0, cursor + valueLength <= headerEnd else { break }
                if valueType == 7, name == ":event-type" || name == ":exception-type" || name == ":error-code" {
                    eventType = String(decoding: bytes[cursor..<(cursor + valueLength)], as: UTF8.self)
                }
                cursor += valueLength
            }

            let payloadStart = offset + 12 + headerLength
            let payloadEnd = offset + total - 4
            if payloadStart < payloadEnd, payloadEnd <= bytes.count {
                let payloadData = Data(bytes[payloadStart..<payloadEnd])
                if let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] {
                    frames.append(Frame(eventType: eventType, payload: json))
                }
            }
            offset += total
        }
        return frames
    }

    // MARK: - CodeWhisperer → Anthropic

    struct TokenUsage: Equatable {
        var uncachedInput = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite = 0

        var isZero: Bool { uncachedInput == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 }
    }

    struct AssembledReply {
        var text = ""
        var toolCalls: [ToolCall] = []
        var credits: Double = 0
        var sawMetering = false
        var reasoningChars = 0
        var contextUsagePercentage: Double?
        var tokenUsage: TokenUsage?

        struct ToolCall {
            let id: String
            var name: String
            var argumentsJSON: String
            var completed = false
        }

        /// Why the reply was cut short, when it was.
        var cutReason: String?
        var stopSequence: String?
        var stopReason: String { cutReason ?? (toolCalls.isEmpty ? "end_turn" : "tool_use") }
        var estimatedOutputTokens: Int {
            let chars = text.utf8.count + reasoningChars
                + toolCalls.reduce(0) { $0 + $1.argumentsJSON.utf8.count }
            return max(1, chars / 4)
        }
    }

    static func assemble(frames: [Frame]) -> AssembledReply {
        var reply = AssembledReply()
        var order: [String] = []
        var byID: [String: AssembledReply.ToolCall] = [:]

        for frame in frames {
            if let reason = (frame.payload["stopReason"] ?? frame.payload["stop_reason"]) as? String,
               reason.lowercased() == "max_tokens" {
                reply.cutReason = "max_tokens"
            }
            switch frame.eventType {
            case "assistantResponseEvent":
                if let content = frame.payload["content"] as? String { reply.text += content }
            case "reasoningContentEvent":
                let text = (frame.payload["text"] as? String) ?? ""
                let redacted = (frame.payload["redactedContent"] as? String) ?? ""
                reply.reasoningChars += text.isEmpty ? redacted.utf8.count : text.utf8.count
            case "contextUsageEvent":
                if let pct = number(frame.payload, "contextUsagePercentage", "context_usage_percentage") {
                    reply.contextUsagePercentage = pct
                }
            case "metadataEvent", "messageMetadataEvent":
                let usage = parseTokenUsage(frame.payload)
                if let usage, !usage.isZero {
                    reply.tokenUsage = usage
                }
                let nested = (frame.payload["tokenUsage"] as? [String: Any]) ?? (frame.payload["usage"] as? [String: Any])
                if let pct = number(nested ?? frame.payload, "contextUsagePercentage", "context_usage_percentage"), pct > 0 {
                    reply.contextUsagePercentage = pct
                }
            case "toolUseEvent":
                guard let id = frame.payload["toolUseId"] as? String else { continue }
                let name = (frame.payload["name"] as? String) ?? ""
                if byID[id] == nil {
                    order.append(id)
                    byID[id] = AssembledReply.ToolCall(id: id, name: name, argumentsJSON: "")
                }
                if !name.isEmpty { byID[id]?.name = name }
                // `input` arrives as incremental JSON fragments that concatenate.
                if let fragment = frame.payload["input"] as? String {
                    byID[id]?.argumentsJSON += fragment
                }
                if frame.payload["stop"] as? Bool == true { byID[id]?.completed = true }
            case "meteringEvent":
                if let usage = frame.payload["usage"] as? Double {
                    reply.credits += usage
                    reply.sawMetering = true
                }
            default:
                break
            }
        }
        reply.toolCalls = order.compactMap { byID[$0] }
        return reply
    }

    /// `tokenUsage` (or `usage`) on metadata events, camelCase or snake_case.
    static func parseTokenUsage(_ payload: [String: Any]) -> TokenUsage? {
        let source = (payload["tokenUsage"] as? [String: Any])
            ?? (payload["usage"] as? [String: Any])
            ?? ((payload["metadata"] as? [String: Any])?["tokenUsage"] as? [String: Any])
            ?? payload
        func int(_ keys: String...) -> Int? {
            for key in keys {
                if let value = source[key] as? NSNumber { return max(0, value.intValue) }
            }
            return nil
        }
        let uncached = int("uncachedInputTokens", "uncached_input_tokens")
        let input = int("inputTokens", "input_tokens")
        let output = int("outputTokens", "output_tokens")
        let cacheRead = int("cacheReadInputTokens", "cache_read_input_tokens")
        let cacheWrite = int("cacheWriteInputTokens", "cache_write_input_tokens", "cacheCreationInputTokens")
        guard uncached != nil || input != nil || output != nil || cacheRead != nil || cacheWrite != nil else {
            return nil
        }
        let reads = cacheRead ?? 0
        let writes = cacheWrite ?? 0
        return TokenUsage(
            uncachedInput: uncached ?? input.map { $0 >= reads + writes ? $0 - reads - writes : $0 } ?? 0,
            output: output ?? 0,
            cacheRead: reads,
            cacheWrite: writes
        )
    }

    private static func number(_ payload: [String: Any], _ keys: String...) -> Double? {
        for key in keys {
            if let value = payload[key] as? NSNumber { return value.doubleValue }
        }
        return nil
    }

    struct UsageFigures: Equatable {
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
        let source: KiroProxyUsageLedger.TokenSource
    }

    /// Kiro's own token counts when it sends them; else context % of the window; else payload bytes/4.
    static func usageFigures(reply: AssembledReply, payloadBytes: Int, contextWindowTokens: Int?) -> UsageFigures {
        if let usage = reply.tokenUsage, !usage.isZero {
            return UsageFigures(
                inputTokens: usage.uncachedInput,
                outputTokens: usage.output > 0 ? usage.output : reply.estimatedOutputTokens,
                cacheReadTokens: usage.cacheRead,
                cacheWriteTokens: usage.cacheWrite,
                source: .kiroMetadata
            )
        }
        if let pct = reply.contextUsagePercentage, pct > 0, let window = contextWindowTokens, window > 0 {
            return UsageFigures(
                inputTokens: max(1, Int((pct / 100 * Double(window)).rounded())),
                outputTokens: reply.estimatedOutputTokens,
                cacheReadTokens: 0,
                cacheWriteTokens: 0,
                source: .contextPercentage
            )
        }
        return UsageFigures(
            inputTokens: estimatedTokens(payloadBytes: payloadBytes),
            outputTokens: reply.estimatedOutputTokens,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            source: .payloadBytes
        )
    }

    static func ledgerEntry(
        reply: AssembledReply,
        delivery: Delivery,
        usage: UsageFigures,
        upstreamModel: String,
        claudeMessageID: String,
        at timestamp: Date = Date()
    ) -> KiroProxyUsageLedger.Entry {
        let account = delivery.credential.ledgerAccount
        return KiroProxyUsageLedger.Entry(
            id: UUID().uuidString,
            timestamp: timestamp,
            model: upstreamModel,
            credits: reply.sawMetering ? reply.credits : nil,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cacheReadTokens: usage.cacheReadTokens,
            cacheWriteTokens: usage.cacheWriteTokens,
            tokenSource: usage.source,
            contextUsagePercentage: reply.contextUsagePercentage,
            account: account,
            accountUserHash: userHash(forAccount: account),
            claudeMessageID: claudeMessageID
        )
    }

    static func newMessageID() -> String {
        "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))"
    }

    private static func usageJSON(_ usage: UsageFigures, includeOutput: Bool) -> [String: Any] {
        var json: [String: Any] = [
            "input_tokens": usage.inputTokens,
            "cache_read_input_tokens": usage.cacheReadTokens,
            "cache_creation_input_tokens": usage.cacheWriteTokens,
        ]
        json["output_tokens"] = includeOutput ? usage.outputTokens : 0
        return json
    }

    static func anthropicMessageJSON(
        reply: AssembledReply,
        model: String,
        usage: UsageFigures,
        messageID: String = newMessageID()
    ) -> [String: Any] {
        var content: [[String: Any]] = []
        if !reply.text.isEmpty {
            content.append(["type": "text", "text": reply.text])
        }
        for call in reply.toolCalls {
            content.append([
                "type": "tool_use",
                "id": call.id,
                "name": call.name,
                "input": parsedToolInput(call.argumentsJSON),
            ])
        }
        if content.isEmpty {
            content.append(["type": "text", "text": ""])
        }
        return [
            "id": messageID,
            "type": "message",
            "role": "assistant",
            "model": model,
            "content": content,
            "stop_reason": reply.stopReason,
            "stop_sequence": reply.stopSequence as Any? ?? NSNull(),
            "usage": usageJSON(usage, includeOutput: true),
        ]
    }

    static func parsedToolInput(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return json
    }

    static func anthropicSSE(
        reply: AssembledReply,
        model: String,
        usage: UsageFigures,
        messageID: String = newMessageID()
    ) -> String {
        func event(_ name: String, _ object: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let json = String(data: data, encoding: .utf8)
            else { return "" }
            return "event: \(name)\ndata: \(json)\n\n"
        }

        var out = event("message_start", [
            "type": "message_start",
            "message": [
                "id": messageID,
                "type": "message",
                "role": "assistant",
                "model": model,
                "content": [],
                "stop_reason": NSNull(),
                "stop_sequence": NSNull(),
                "usage": usageJSON(usage, includeOutput: false),
            ],
        ])

        var index = 0
        if !reply.text.isEmpty {
            out += event("content_block_start", [
                "type": "content_block_start", "index": index,
                "content_block": ["type": "text", "text": ""],
            ])
            out += event("content_block_delta", [
                "type": "content_block_delta", "index": index,
                "delta": ["type": "text_delta", "text": reply.text],
            ])
            out += event("content_block_stop", ["type": "content_block_stop", "index": index])
            index += 1
        }

        for call in reply.toolCalls {
            out += event("content_block_start", [
                "type": "content_block_start", "index": index,
                "content_block": ["type": "tool_use", "id": call.id, "name": call.name, "input": [:]],
            ])
            out += event("content_block_delta", [
                "type": "content_block_delta", "index": index,
                "delta": ["type": "input_json_delta", "partial_json": call.argumentsJSON],
            ])
            out += event("content_block_stop", ["type": "content_block_stop", "index": index])
            index += 1
        }

        out += event("message_delta", [
            "type": "message_delta",
            "delta": ["stop_reason": reply.stopReason, "stop_sequence": reply.stopSequence as Any? ?? NSNull()],
            "usage": ["output_tokens": usage.outputTokens],
        ])
        out += event("message_stop", ["type": "message_stop"])
        return out
    }

    // MARK: - Upstream call

    /// The request as actually POSTed on the attempt that succeeded, and who paid for it.
    struct Delivery: Equatable {
        let payloadBytes: Int
        let credential: Credential
    }

    enum CallResult {
        case success(AssembledReply, Delivery)
        case failure(status: Int, message: String)
    }

    typealias FrameSink = (Frame) async throws -> Void
    typealias AccountPost = (KiroAccountPool.Candidate, [String: Any], @escaping FrameSink) async -> CallResult

    static func postAccount(_ account: KiroAccountPool.Candidate, payload: [String: Any], onFrame: @escaping FrameSink) async -> CallResult {
        guard let url = URL(string: "https://codewhisperer.\(account.region).amazonaws.com/generateAssistantResponse") else {
            return .failure(status: 500, message: "Could not build the Kiro request")
        }
        var body = payload
        if let arn = account.profileArn, !arn.isEmpty { body["profileArn"] = arn }
        return await postKiro(url: url, token: account.token, credential: account.credential, payload: body, onFrame: onFrame)
    }

    static func send(
        conversationState: [String: Any], systemPrompt: String = "",
        onFrame: FrameSink? = nil,
        pool: KiroAccountPool = .shared,
        readCandidates: (Credential?) async -> [KiroAccountPool.Candidate] = { await accountCandidates(forceRefresh: $0) },
        post: AccountPost = postAccount
    ) async -> CallResult {
        let result = await sendToPool(
            conversationState: conversationState, systemPrompt: systemPrompt, onFrame: onFrame,
            pool: pool, readCandidates: readCandidates, post: post
        )
        guard case .failure(let status, let message) = result else { return result }
        let plain = plainMessage(status: status, message: message)
        if plain != message { NSLog("[Kiro] Request failed (%d): %@", status, message) }
        return .failure(status: status, message: plain)
    }

    /// Kiro's errors are JSON with internal codes. Our own messages pass through.
    static func plainMessage(status: Int, message: String) -> String {
        let upper = message.uppercased()
        if upper.contains("MONTHLY_REQUEST_COUNT") || upper.contains("MONTHLY REQUEST LIMIT") || status == 402 {
            return "This Kiro account has used its monthly allowance. Add another Kiro account in VibeRouter, or wait until it resets."
        }
        if upper.contains("INVALID_MODEL_ID") || upper.contains("MODEL_NOT_SUPPORTED") {
            return "Your Kiro account cannot use this model. Choose another model."
        }
        if upper.contains("CONTENT_LENGTH_EXCEEDS_THRESHOLD") || upper.contains("PROMPT_TOO_LONG") {
            return "This conversation is too long for Kiro. Compact it or start a new one, then try again."
        }
        guard message.contains("{") || upper.contains("EXCEPTION") || message.isEmpty else { return message }
        switch status {
        case 401, 403: return "Kiro did not accept this sign-in. Sign in to Kiro again in VibeRouter."
        case 429: return "Kiro is limiting requests right now. Wait a minute, then try again."
        case 400..<500: return "Kiro did not accept this request. Start a new conversation or choose another model. VibeRouter's log has the details."
        default: return "Kiro had a problem while answering. Try again."
        }
    }

    private static func sendToPool(
        conversationState: [String: Any], systemPrompt: String,
        onFrame: FrameSink?,
        pool: KiroAccountPool,
        readCandidates: (Credential?) async -> [KiroAccountPool.Candidate],
        post: AccountPost
    ) async -> CallResult {
        var candidates = await readCandidates(nil)
        let current = conversationState["currentMessage"] as? [String: Any]
        let user = current?["userInputMessage"] as? [String: Any]
        let model = user?["modelId"] as? String ?? "auto"
        let originalPayload = trimHistory(in: requestPayload(conversationState: conversationState), systemPrompt: systemPrompt, maxBytes: maxRequestBytes)
        var tried = Set<String>()
        while var account = await pool.select(candidates, model: model, excluding: tried) {
            tried.insert(account.identity)
            var payload = originalPayload
            var refreshed = false
            for attempt in 0...3 {
                if Task.isCancelled { return .failure(status: 499, message: "Request cancelled") }
                guard payloadByteCount(payload) <= maxRequestBytes else {
                    return .failure(status: 413, message: "The current message or attachments exceed Kiro's input limit. Compact the conversation or split the message and retry.")
                }
                var delivered = false
                let result = await post(account, payload, { frame in
                    // Metadata/heartbeats do not expose content and cannot prevent failover.
                    if frame.eventType == "toolUseEvent"
                        || (frame.eventType == "assistantResponseEvent" && !(frame.payload["content"] as? String ?? "").isEmpty) {
                        delivered = true
                    }
                    try await onFrame?(frame)
                })
                guard case .failure(let status, let message) = result else {
                    await pool.succeeded(account, model: model)
                    return result
                }
                if Task.isCancelled { return result }
                // Cool down even a partially delivered failure, but never replay
                // that response: it could duplicate visible content or tool calls.
                if delivered {
                    await pool.failed(account, model: model, status: status, message: message)
                    return result
                }
                if status == 401, !refreshed, attempt < 3 {
                    refreshed = true
                    candidates = await readCandidates(account.credential)
                    if let fresh = candidates.first(where: { $0.credential == account.credential }) {
                        account = fresh
                        tried.insert(account.identity)
                        continue
                    }
                }
                if payload["additionalModelRequestFields"] != nil,
                   message.contains("additionalModelRequestFields"), attempt < 3 {
                    payload.removeValue(forKey: "additionalModelRequestFields")
                    continue
                }
                if message.contains("CONTENT_LENGTH_EXCEEDS_THRESHOLD") || message.contains("PROMPT_TOO_LONG") {
                    guard attempt < 3 else { return result }
                    let bytes = payloadByteCount(payload)
                    let smaller = trimHistory(in: payload, systemPrompt: systemPrompt, maxBytes: max(80_000, bytes * 7 / 10))
                    guard payloadByteCount(smaller) < bytes else {
                        return .failure(status: 413, message: "The current message exceeds Kiro's input limit. Shorten the message or tool output and retry.")
                    }
                    payload = smaller
                    continue
                }
                guard await pool.failed(account, model: model, status: status, message: message) else { return result }
                NSLog("[Kiro] %@ failed (%d); trying the next enabled account for %@", account.credential.ledgerAccount, status, model)
                break
            }
        }
        return await pool.unavailable(candidates, model: model)
    }

    static func payloadByteCount(_ payload: [String: Any]) -> Int {
        (try? JSONSerialization.data(withJSONObject: payload).count) ?? Int.max
    }

    /// Remove complete old user/assistant pairs. Results on the new first user
    /// belonged to the removed assistant, so strip those too. Carry the system
    /// prompt forward because Kiro has no separate system field.
    static func trimHistory(
        in payload: [String: Any], systemPrompt: String, maxBytes: Int
    ) -> [String: Any] {
        var result = payload
        guard var state = result["conversationState"] as? [String: Any],
              var history = state["history"] as? [[String: Any]],
              var current = state["currentMessage"] as? [String: Any]
        else { return result }

        let currentUser = current["userInputMessage"] as? [String: Any] ?? [:]
        let currentContext = currentUser["userInputMessageContext"] as? [String: Any] ?? [:]
        let hasCurrentResults = !(currentContext["toolResults"] as? [[String: Any]] ?? []).isEmpty
        let minimumHistory = hasCurrentResults ? 2 : 0

        let total = payloadByteCount(result)
        if total > maxBytes, history.count > minimumHistory {
            /// The turn at `index` as it must look once it opens the history.
            func opening(_ index: Int) -> [String: Any] {
                var user = history[index]["userInputMessage"] as? [String: Any] ?? [:]
                if var context = user["userInputMessageContext"] as? [String: Any] {
                    context.removeValue(forKey: "toolResults")
                    user["userInputMessageContext"] = context.isEmpty ? nil : context
                }
                let text = (user["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                // A tool-result-only turn cannot begin a Kiro history. Give
                // the remaining assistant a plain user turn to answer.
                user["content"] = text.isEmpty ? "Earlier tool output was omitted." : text
                return ["userInputMessage": user]
            }
            // Each turn is measured once. Measuring the whole request after every removal
            // took half a minute on long conversations.
            let prefix = systemPrompt.isEmpty ? "" : systemPrompt + "\n\n"
            let prefixBytes = payloadByteCount(["": prefix]) - payloadByteCount(["": ""])
            let sizes = history.map(payloadByteCount)
            var keptBytes = sizes.reduce(0, +) + max(0, sizes.count - 1)
            let otherBytes = total - keptBytes
            var removed = 0
            var size = total
            while size > maxBytes, history.count - removed > minimumHistory, history.count - removed >= 2 {
                keptBytes -= sizes[removed] + sizes[removed + 1] + 2
                removed += 2
                size = removed == history.count
                    ? otherBytes + prefixBytes
                    : otherBytes + keptBytes - sizes[removed] + payloadByteCount(opening(removed)) + prefixBytes
            }
            if removed == 0 {
                // Nothing can be dropped, and the first turn already carries the system prompt.
            } else if removed < history.count {
                var first = opening(removed)
                var user = first["userInputMessage"] as? [String: Any] ?? [:]
                user["content"] = prefix + (user["content"] as? String ?? "")
                first["userInputMessage"] = user
                history = [first] + history[(removed + 1)...]
            } else {
                history = []
                var user = currentUser
                user["content"] = prefix + (user["content"] as? String ?? "")
                current["userInputMessage"] = user
            }
            state["history"] = history
            state["currentMessage"] = current
            result["conversationState"] = state
        }

        // A single shell result can itself exceed the whole request budget.
        // Keep its beginning and end so the model sees both the command output
        // and any trailing diagnostics, with an explicit omission marker.
        if payloadByteCount(result) > maxBytes,
           var user = current["userInputMessage"] as? [String: Any],
           var context = user["userInputMessageContext"] as? [String: Any],
           var results = context["toolResults"] as? [[String: Any]], !results.isEmpty {
            let cap = max(2_000, maxBytes / max(4, results.count * 4))
            var changed = false
            for index in results.indices {
                guard var content = results[index]["content"] as? [[String: Any]] else { continue }
                for item in content.indices {
                    guard let text = content[item]["text"] as? String, text.utf8.count > cap else { continue }
                    content[item]["text"] = shortened(text, limit: cap)
                    changed = true
                }
                results[index]["content"] = content
            }
            if changed {
                context["toolResults"] = results
                user["userInputMessageContext"] = context
                current["userInputMessage"] = user
                state["currentMessage"] = current
                result["conversationState"] = state
            }
        }
        return result
    }

    static func postKiro(
        url: URL, token: String, credential: Credential, payload: [String: Any],
        onFrame: @escaping (Frame) async throws -> Void
    ) async -> CallResult {
        var payload = payload
        var limit = KiroOutputLimit(payload.removeValue(forKey: limitsKey) as? [String: Any])
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(status: 500, message: "Could not build the Kiro request")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-amz-json-1.0", forHTTPHeaderField: "Content-Type")
        request.setValue("aws-sdk-rust/kiro", forHTTPHeaderField: "User-Agent")
        do {
            let (bytes, response) = try await upstreamSession.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(status: 502, message: "No response from Kiro")
            }
            guard (200...299).contains(http.statusCode) else {
                var data = Data()
                for try await byte in bytes {
                    if data.count >= 64_000 { break }
                    data.append(byte)
                }
                // Kept as sent: `send` and the account pool look for Kiro's codes in it.
                return .failure(status: http.statusCode, message: String(decoding: data, as: UTF8.self))
            }
            var decoder = KiroEventDecoder()
            var frames: [Frame] = []
            for try await byte in bytes {
                try Task.checkCancellation()
                if let frame = try decoder.append(byte) {
                    if let failure = KiroEventDecoder.failure(frame) { return failure }
                    let visible = limit.admit(frame)
                    frames.append(visible)
                    try await onFrame(visible)
                    if limit.reached { bytes.task.cancel(); break }
                }
            }
            if !limit.reached { try decoder.finish() }
            if let rest = limit.flush() {
                frames.append(rest)
                try await onFrame(rest)
            }
            var reply = assemble(frames: frames)
            if let reason = limit.stopReason {
                reply.cutReason = reason
                reply.stopSequence = limit.stopSequence
            }
            // A call cut off by the limit is expected, and must not run half-written.
            if reply.cutReason != nil { reply.toolCalls.removeAll { !$0.completed } }
            guard !reply.text.isEmpty || !reply.toolCalls.isEmpty || reply.cutReason != nil else {
                return .failure(status: 502, message: "Kiro returned an empty response. Retry the turn.")
            }
            for index in reply.toolCalls.indices {
                // No-argument tools may send an empty input followed by stop.
                // A syntactically complete object without stop can still be a
                // stream cut off between frames; never release that tool call.
                if reply.toolCalls[index].argumentsJSON.isEmpty, reply.toolCalls[index].completed {
                    reply.toolCalls[index].argumentsJSON = "{}"
                }
                let call = reply.toolCalls[index]
                guard call.completed, !call.name.isEmpty, let data = call.argumentsJSON.data(using: .utf8),
                      (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
                    return .failure(status: 502, message: "Kiro returned an incomplete tool call. Retry the turn.")
                }
            }
            return .success(
                reply,
                Delivery(payloadBytes: body.count, credential: credential)
            )
        } catch {
            return .failure(status: 502, message: error.localizedDescription)
        }
    }

    private static let upstreamSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 1800
        return URLSession(configuration: config)
    }()
}
