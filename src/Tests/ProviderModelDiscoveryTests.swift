import XCTest
@testable import CLIProxyMenuBar

final class ProviderModelDiscoveryTests: XCTestCase {
    private let base = "https://opencode.ai/zen/go/v1"

    private func root(models: [[String: String]] = [["name": "glm-5.2", "alias": "glm-5.2"]]) -> [String: Any] {
        [
            "port": 18318,
            "api-keys": ["synthetic-local-key"],
            "openai-compatibility": [
                ["name": "opencode-go", "base-url": base + "/", "headers": ["x-opencode-session": "viberouter"],
                 "api-key-entries": [["api-key": "synthetic-go-key"]], "models": models],
                ["name": "experientiallabs", "base-url": "https://api.example.test/v1",
                 "api-key-entries": [["api-key": "synthetic-el-key"]], "models": [] as [[String: String]]],
            ],
            "claude-api-key": [["api-key": ConfigComposer.kiroBridgeAPIKey, "models": [["name": "kiro/auto", "alias": "kiro/auto"]]]],
        ]
    }

    private func models(_ root: [String: Any], _ provider: String) -> [[String: String]] {
        let entry = ConfigComposer.stringKeyedDictionaryArray(root["openai-compatibility"])
            .first { $0["name"] as? String == provider }
        return (entry?["models"] as? [[String: String]]) ?? []
    }

    private func snapshot(_ providers: [String: [String]], reserved: [String]? = []) -> ProviderModelDiscovery.Snapshot {
        var snapshot = ProviderModelDiscovery.Snapshot()
        for (id, ids) in providers {
            let url = id == "opencode-go" ? base : "https://api.example.test/v1"
            snapshot.providers[id] = .init(baseURL: url, models: ids, fetchedAt: Date())
        }
        snapshot.reservedModelIDs = reserved
        return snapshot
    }

    func testNewUpstreamModelsAreAddedNextToConfiguredOnes() {
        let result = ProviderModelDiscovery.applying(
            snapshot(["opencode-go": ["glm-5.2", "deepseek-v4.1-flash", "glm-5.3"]]), to: root())
        XCTAssertEqual(models(result, "opencode-go"), [
            ["name": "glm-5.2", "alias": "glm-5.2"],
            ["name": "deepseek-v4.1-flash", "alias": "deepseek-v4.1-flash"],
            ["name": "glm-5.3", "alias": "glm-5.3"],
        ])
    }

    func testModelsServedElsewhereArePrefixedSoTrafficIsNotSplit() {
        let result = ProviderModelDiscovery.applying(
            snapshot(["opencode-go": ["gpt-6-luna", "glm-5.3", "kiro/auto"], "experientiallabs": ["glm-5.3", "hermes-5"]],
                     reserved: ["gpt-6-luna"]),
            to: root())
        XCTAssertEqual(models(result, "opencode-go").map { $0["alias"]! },
                       ["glm-5.2", "opencode-go/gpt-6-luna", "glm-5.3", "opencode-go/kiro/auto"])
        XCTAssertEqual(models(result, "experientiallabs").map { $0["alias"]! },
                       ["experientiallabs/glm-5.3", "hermes-5"], "the first provider keeps the bare name")
    }

    func testOAuthFamiliesArePrefixedUntilTheBackendListIsKnown() {
        let result = ProviderModelDiscovery.applying(snapshot(["opencode-go": ["claude-haiku-5-5", "kimi-k3"]], reserved: nil), to: root())
        XCTAssertEqual(models(result, "opencode-go").map { $0["alias"]! }, ["glm-5.2", "opencode-go/claude-haiku-5-5", "kimi-k3"])
    }

    /// The backend list was read while the Claude login was signed out, so it lacks Claude models.
    func testOAuthFamiliesStayPrefixedWhenTheirLoginIsMissingFromTheBackendList() {
        let result = ProviderModelDiscovery.applying(
            snapshot(["opencode-go": ["claude-opus-5-5", "gemini-4-pro", "kimi-k3"]], reserved: ["gpt-6-luna"]), to: root())
        XCTAssertEqual(models(result, "opencode-go").map { $0["alias"]! },
                       ["glm-5.2", "opencode-go/claude-opus-5-5", "opencode-go/gemini-4-pro", "kimi-k3"])
    }

    func testReservedNamesOutliveASignedOutLogin() async {
        let fetch: ProviderModelDiscovery.Fetch = { request in
            guard request.url?.absoluteString == "http://127.0.0.1:18318/v1/models" else { return (503, Data()) }
            return (200, Data(#"{"data":[{"id":"gpt-6-luna","owned_by":"openai"}]}"#.utf8))
        }
        let previous = snapshot([:], reserved: ["hermes-claude-mix"])
        let next = await ProviderModelDiscovery.refreshed(previous, runtimeRoot: root(), force: true, fetch: fetch)
        XCTAssertEqual(next.reservedModelIDs, ["gpt-6-luna", "hermes-claude-mix"])
    }

    func testNonChatModelsUnsafeIDsAndOptOutsAreSkipped() {
        let ids = ["text-embedding-3-small", "tts-1", "gpt-image-2", "veo-3.1-generate-preview", "eleven_v3", "bad id", "../x", "hy4"]
        let applied = ProviderModelDiscovery.applying(snapshot(["opencode-go": ids]), to: root())
        XCTAssertEqual(models(applied, "opencode-go").map { $0["alias"]! }, ["glm-5.2", "hy4"])

        let optedOut = ProviderModelDiscovery.applying(snapshot(["opencode-go": ids]), to: root(), optedOut: ["opencode-go"])
        XCTAssertEqual(models(optedOut, "opencode-go").count, 1)
    }

    func testCacheForAnotherBaseURLIsIgnored() {
        var stale = snapshot(["opencode-go": ["glm-5.3"]])
        stale.providers["opencode-go"]?.baseURL = "https://old.example.test/v1"
        XCTAssertEqual(models(ProviderModelDiscovery.applying(stale, to: root()), "opencode-go").count, 1)
    }

    func testOptOutKeyIsReadFromConfigAndStrippedForTheBackend() {
        var base = root()
        var entries = ConfigComposer.stringKeyedDictionaryArray(base["openai-compatibility"])
        entries[0][ProviderModelDiscovery.optOutKey] = false
        base["openai-compatibility"] = entries
        XCTAssertEqual(ProviderModelDiscovery.optedOutProviderIDs(in: base), ["opencode-go"])
        XCTAssertTrue(ConfigComposer.uiMetadataKeys.contains(ProviderModelDiscovery.optOutKey))
    }

    func testRefreshFetchesWithProviderHeadersAndKeepsListsOnFailure() async {
        var requests: [URLRequest] = []
        let fetch: ProviderModelDiscovery.Fetch = { request in
            requests.append(request)
            switch request.url?.absoluteString {
            case "\(self.base)/models":
                return (200, Data(#"{"data":[{"id":"glm-5.3"},{"id":"deepseek-v4.1-flash"},{"id":"glm-5.3"}]}"#.utf8))
            case "http://127.0.0.1:18318/v1/models":
                return (200, Data(#"{"data":[{"id":"gpt-6-luna","owned_by":"openai"},{"id":"glm-5.2","owned_by":"opencode-go"}]}"#.utf8))
            default:
                return (503, Data())
            }
        }
        var previous = snapshot(["experientiallabs": ["hermes-5"]])
        previous.providers["experientiallabs"]?.fetchedAt = .distantPast
        let next = await ProviderModelDiscovery.refreshed(previous, runtimeRoot: root(), force: false, fetch: fetch)

        XCTAssertEqual(next.providers["opencode-go"]?.models, ["glm-5.3", "deepseek-v4.1-flash"])
        XCTAssertEqual(next.providers["opencode-go"]?.baseURL, base, "trailing slash is normalised")
        XCTAssertEqual(next.providers["experientiallabs"]?.models, ["hermes-5"], "a failed fetch keeps the last list")
        XCTAssertEqual(next.reservedModelIDs, ["gpt-6-luna"], "compatible providers' own models are not reserved")

        let go = requests.first { $0.url?.host == "opencode.ai" }
        XCTAssertEqual(go?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-go-key")
        XCTAssertEqual(go?.value(forHTTPHeaderField: "x-opencode-session"), "viberouter")
        XCTAssertFalse(next.sameContent(as: previous))

        requests.removeAll()
        let again = await ProviderModelDiscovery.refreshed(next, runtimeRoot: root(), force: false, fetch: fetch)
        XCTAssertEqual(requests.compactMap { $0.url?.host }, ["api.example.test"], "fresh lists are not refetched")
        XCTAssertTrue(again.sameContent(as: next))
    }

    func testSnapshotRoundTripsThroughDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = snapshot(["opencode-go": ["glm-5.3"]], reserved: ["gpt-6-luna"])
        ProviderModelDiscovery.save(original, to: url)
        XCTAssertTrue(ProviderModelDiscovery.load(from: url).sameContent(as: original))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
