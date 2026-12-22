import Foundation

/// Keeps every OpenAI-compatible provider's model list in step with its live
/// `/models` endpoint, so new upstream models appear without an app update.
/// An entry can opt out with `discover-models: false`.
enum ProviderModelDiscovery {
    static let optOutKey = "discover-models"
    static let refreshInterval: TimeInterval = 6 * 3600
    static let maxModelsPerProvider = 500

    struct Snapshot: Codable, Equatable {
        struct Provider: Codable, Equatable {
            var baseURL: String
            var models: [String]
            var fetchedAt: Date
        }
        var providers: [String: Provider] = [:]
        /// Model IDs other backends (OAuth logins, the Kiro bridge) already serve.
        var reservedModelIDs: [String]?
        var reservedFetchedAt: Date?

        func sameContent(as other: Snapshot) -> Bool {
            reservedModelIDs.map(Set.init) == other.reservedModelIDs.map(Set.init)
                && providers.mapValues { [$0.baseURL] + $0.models } == other.providers.mapValues { [$0.baseURL] + $0.models }
        }
    }

    typealias Fetch = (URLRequest) async -> (status: Int, data: Data)?

    static var cacheURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support.appendingPathComponent("VibeRouter", isDirectory: true).appendingPathComponent("discovered-models.json")
    }

    static func load(from url: URL? = cacheURL) -> Snapshot {
        guard let url, let data = try? Data(contentsOf: url) else { return Snapshot() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Snapshot.self, from: data)) ?? Snapshot()
    }

    static func save(_ snapshot: Snapshot, to url: URL? = cacheURL) {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Parsing

    static func parseModelIDs(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let items: [Any]
        if let root = json as? [String: Any] {
            items = root["data"] as? [Any] ?? root["models"] as? [Any] ?? []
        } else {
            items = json as? [Any] ?? []
        }
        var seen = Set<String>()
        return items.compactMap { item -> String? in
            let raw = (item as? [String: Any]).flatMap { $0["id"] as? String ?? $0["name"] as? String } ?? item as? String
            guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), isSafeModelID(id) else { return nil }
            return seen.insert(id).inserted ? id : nil
        }
        .prefix(maxModelsPerProvider)
        .map { $0 }
    }

    /// Upstream IDs are untrusted input that ends up in the backend config.
    static func isSafeModelID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128
            && id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:@+/-]*$"#, options: .regularExpression) != nil
    }

    /// Embedding, speech, image and video models cannot serve chat requests.
    static func isChatModel(_ id: String) -> Bool {
        id.range(
            of: #"(embed|rerank|moderation|whisper|transcri|tts|speech|audio|dall-e|image|imagine|video|veo-|eleven_|scribe)"#,
            options: [.regularExpression, .caseInsensitive]
        ) == nil
    }

    /// First-party model families. A third-party provider never takes these bare names.
    static func isLikelyServedByOAuthProvider(_ id: String) -> Bool {
        id.range(of: #"^(gpt-|chatgpt-|codex-|claude-|gemini-|grok-|o[134](-|$))"#, options: .regularExpression) != nil
    }

    // MARK: - Composition

    static func optedOutProviderIDs(in root: [String: Any]) -> Set<String> {
        Set(ConfigComposer.stringKeyedDictionaryArray(root["openai-compatibility"]).compactMap { entry in
            guard entry[optOutKey] as? Bool == false else { return nil }
            return ConfigComposer.normalizedString(entry["name"])
        })
    }

    /// Appends discovered models to each provider. A model another provider
    /// already serves is exposed as `provider/model`, so adding it never
    /// diverts that model's traffic away from the account it used before.
    static func applying(_ snapshot: Snapshot, to root: [String: Any], optedOut: Set<String> = []) -> [String: Any] {
        var entries = ConfigComposer.stringKeyedDictionaryArray(root["openai-compatibility"])
        guard !entries.isEmpty else { return root }

        func served(_ entry: [String: Any]) -> [String] {
            ConfigComposer.stringKeyedDictionaryArray(entry["models"]).flatMap { model in
                [model["alias"], model["name"]].compactMap { ConfigComposer.normalizedString($0) }
            }
        }
        var claimed = Set(snapshot.reservedModelIDs ?? [])
        claimed.formUnion(entries.flatMap(served))
        claimed.formUnion(ConfigComposer.stringKeyedDictionaryArray(root["claude-api-key"]).flatMap(served))

        for index in entries.indices {
            guard let providerID = ConfigComposer.normalizedString(entries[index]["name"]),
                  !optedOut.contains(providerID),
                  let discovered = snapshot.providers[providerID],
                  discovered.baseURL == normalizedBaseURL(entries[index]["base-url"])
            else { continue }

            var models = ConfigComposer.stringKeyedDictionaryArray(entries[index]["models"])
            let configuredNames = Set(models.compactMap { ConfigComposer.normalizedString($0["name"]) })
            for id in discovered.models where isChatModel(id) && isSafeModelID(id) && !configuredNames.contains(id) {
                // First-party names always stay with their own logins, even if the
                // backend's list was read while that login was signed out.
                let taken = claimed.contains(id) || isLikelyServedByOAuthProvider(id)
                let alias = taken ? "\(providerID)/\(id)" : id
                guard !claimed.contains(alias) else { continue }
                claimed.insert(alias)
                models.append(["name": id, "alias": alias])
            }
            entries[index]["models"] = models
        }

        var result = root
        result["openai-compatibility"] = entries
        return result
    }

    // MARK: - Refresh

    /// Fetches providers whose cache is missing, stale or points at another
    /// base URL (all of them when `force`). A failed fetch keeps the old list.
    static func refreshed(
        _ previous: Snapshot,
        runtimeRoot: [String: Any],
        optedOut: Set<String> = [],
        force: Bool,
        now: Date = Date(),
        fetch: Fetch = liveFetch
    ) async -> Snapshot {
        var next = previous
        let entries = ConfigComposer.stringKeyedDictionaryArray(runtimeRoot["openai-compatibility"])

        for entry in entries {
            guard let providerID = ConfigComposer.normalizedString(entry["name"]),
                  !optedOut.contains(providerID),
                  let baseURL = normalizedBaseURL(entry["base-url"]),
                  let apiKey = ConfigComposer.stringKeyedDictionaryArray(entry["api-key-entries"])
                    .lazy.compactMap({ ConfigComposer.normalizedString($0["api-key"]) }).first
            else { continue }
            if !force, let cached = previous.providers[providerID], cached.baseURL == baseURL,
               now.timeIntervalSince(cached.fetchedAt) < refreshInterval { continue }
            guard let url = URL(string: baseURL + "/models") else { continue }

            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            for (name, value) in ConfigComposer.stringKeyedDictionary(entry["headers"] ?? [:]) ?? [:] {
                if let value = value as? String { request.setValue(value, forHTTPHeaderField: name) }
            }
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            guard let response = await fetch(request), (200...299).contains(response.status) else {
                NSLog("[ModelDiscovery] Could not list %@ models; keeping the previous list", providerID)
                continue
            }
            let ids = parseModelIDs(response.data)
            guard !ids.isEmpty else { continue }
            next.providers[providerID] = .init(baseURL: baseURL, models: ids, fetchedAt: now)
        }

        let reservedStale = previous.reservedFetchedAt.map { now.timeIntervalSince($0) >= refreshInterval } ?? true
        if force || reservedStale || previous.reservedModelIDs == nil,
           let reserved = await backendReservedModelIDs(runtimeRoot: runtimeRoot, fetch: fetch) {
            // A name once served by a login stays reserved, so a signed-out or exhausted
            // account never hands its model names to a third-party provider.
            next.reservedModelIDs = Set(reserved).union(previous.reservedModelIDs ?? []).sorted()
            next.reservedFetchedAt = now
        }
        return next
    }

    /// Models the running backend serves from anything but an OpenAI-compatible entry.
    static func backendReservedModelIDs(runtimeRoot: [String: Any], fetch: Fetch) async -> [String]? {
        let port = runtimeRoot["port"] as? Int ?? ProxyPorts.backend
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        if let key = ConfigComposer.stringArray(runtimeRoot["api-keys"]).first {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        guard let response = await fetch(request), (200...299).contains(response.status),
              let root = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              let data = root["data"] as? [[String: Any]]
        else { return nil }
        let compatibleProviders = Set(ConfigComposer.stringKeyedDictionaryArray(runtimeRoot["openai-compatibility"])
            .compactMap { ConfigComposer.normalizedString($0["name"]) })
        return Array(Set(data.compactMap { model -> String? in
            guard let id = model["id"] as? String, !compatibleProviders.contains(model["owned_by"] as? String ?? "") else { return nil }
            return id
        }))
    }

    static func liveFetch(_ request: URLRequest) async -> (status: Int, data: Data)? {
        guard let (data, response) = try? await AppHTTP.session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }

    static func normalizedBaseURL(_ value: Any?) -> String? {
        guard var base = ConfigComposer.normalizedString(value) else { return nil }
        while base.hasSuffix("/") { base.removeLast() }
        return base.isEmpty ? nil : base
    }

    /// Names of models added to a provider since the previous snapshot, for the log.
    static func newModels(in next: Snapshot, since previous: Snapshot) -> [String: [String]] {
        next.providers.reduce(into: [:]) { result, element in
            let old = Set(previous.providers[element.key]?.models ?? [])
            let added = element.value.models.filter { !old.contains($0) && isChatModel($0) }
            if !added.isEmpty { result[element.key] = added }
        }
    }
}
