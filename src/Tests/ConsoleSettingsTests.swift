import XCTest
@testable import CLIProxyMenuBar

/// Everything the console can change has to be there after VibeRouter writes the configuration again.
final class ConsoleSettingsTests: XCTestCase {
    private static let base: [String: Any] = [
        "auth-dir": "~/.cli-proxy-api", "port": 8318, "debug": false, "request-retry": 3,
        "api-keys": ["config-key"], "routing": ["strategy": "round-robin", "disabled-models": ["old-model"]],
        "oauth-excluded-models": ["gemini-cli": ["gemini-1"]],
        "openai-compatibility": [
            ["name": "example-ai", "base-url": "https://api.example.com/v1", "models": [["name": "m1", "alias": "m1"], ["name": "m2", "alias": "m2"]]],
            ["name": "other-ai", "base-url": "https://other.example.com/v1", "api-key-entries": [["api-key": "inline-key"]], "models": [["name": "o1", "alias": "o1"]]],
        ],
    ]

    private static var inputs: RuntimeConfigInputs {
        RuntimeConfigInputs(
            disabledOAuthProviderKeys: ["codex"],
            customProviderAuthRecords: [
                ConfigProviderAuthRecord(providerID: "example-ai", apiKey: "stored-key-1", isDisabled: false),
                ConfigProviderAuthRecord(providerID: "example-ai", apiKey: "stored-key-2", isDisabled: false),
            ],
            kiroModelIDs: ["kiro/auto"], proxyPort: 8317, localAPIKey: "local-key", ownAccessKeys: ["local-key", "viberouter"], managementKey: "management-key"
        )
    }

    private struct Session {
        let store = RuntimeConfigStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("console-\(UUID().uuidString)"))
        var inputs = ConsoleSettingsTests.inputs
        var removed: [(provider: String, key: String)] = []

        var runtime: [String: Any] { ConsoleSettings.loadRuntime(store.runtimeURL) ?? [:] }
        private var base: [String: Any] { ConsoleSettings.applying(store.overlay, to: ConsoleSettingsTests.base) }

        /// What the app does on every start and every settings change.
        mutating func regenerate() throws {
            removed = try store.captureConsoleEdits(base: base, inputs: inputs)
            try store.write(ConfigComposer.runtimeRoot(base: base, overlay: store.overlay, inputs: inputs))
        }

        /// What the backend does when the console saves something.
        func edit(_ change: (inout [String: Any]) -> Void) throws {
            var root = runtime
            change(&root)
            try ConsoleSettings.save(root, to: store.runtimeURL)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: store.directory) }
    }

    private func text(_ value: Any?) -> String {
        guard let value else { return "nil" }
        return (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    /// Edits, regenerates twice, and expects the edited value both times.
    private func assertSurvives(_ path: [String], _ value: Any?, file: StaticString = #file, line: UInt = #line) throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit { Self.set(value, at: path, in: &$0) }
        let expected = text(Self.get(path, in: session.runtime))
        for round in 1...2 {
            try session.regenerate()
            XCTAssertEqual(text(Self.get(path, in: session.runtime)), expected, "\(path.joined(separator: ".")) round \(round)", file: file, line: line)
        }
        XCTAssertEqual(Set(session.store.overlay.keys), [path[0]], "only the change is kept", file: file, line: line)
    }

    private static func set(_ value: Any?, at path: [String], in root: inout [String: Any]) {
        guard path.count > 1 else { root[path[0]] = value; return }
        var child = root[path[0]].flatMap(ConfigComposer.stringKeyedDictionary) ?? [:]
        set(value, at: Array(path.dropFirst()), in: &child)
        root[path[0]] = child
    }

    private static func get(_ path: [String], in root: [String: Any]) -> Any? {
        path.dropFirst().reduce(root[path[0]]) { $0.flatMap(ConfigComposer.stringKeyedDictionary)?[$1] }
    }

    func testEveryPlainSettingSurvives() throws {
        let edits: [([String], Any?)] = [
            (["debug"], true), (["logging-to-file"], true), (["logs-max-total-size-mb"], 50), (["error-logs-max-files"], 5),
            (["usage-statistics-enabled"], true), (["request-log"], true), (["ws-auth"], true), (["force-model-prefix"], true),
            (["proxy-url"], "socks5://user:secret@127.0.0.1:1080"), (["request-retry"], 7), (["max-retry-interval"], 45),
            (["quota-exceeded", "switch-project"], true), (["quota-exceeded", "switch-preview-model"], true),
            (["routing", "strategy"], "fill-first"), (["routing", "disabled-models"], ["m1", "o1"]), (["routing", "disabled-models"], [String]()),
            (["routing", "model-priority"], ["gpt-6": ["codex", "example-ai"]]),
            (["routing", "model-failover"], [["from": "gpt-6", "to": ["kiro/auto"]]]),
            (["oauth-excluded-models", "claude"], ["claude-old"]), (["oauth-excluded-models", "gemini-cli"], ["gemini-1", "gemini-2"]),
            (["oauth-model-alias"], ["claude": [["name": "claude-opus-5-5", "alias": "best"]]]),
            (["ampcode", "upstream-url"], "https://amp.example.com"), (["ampcode", "upstream-api-key"], "amp-key"),
            (["ampcode", "restrict-management-to-localhost"], true), (["ampcode", "force-model-mappings"], true),
            (["ampcode", "model-mappings"], [["from": "a", "to": "b"]]),
            (["ampcode", "upstream-api-keys"], [["upstream-api-key": "k", "api-keys": ["config-key"]]]),
            (["gemini-api-key"], [["api-key": "g-key"]]), (["codex-api-key"], [["api-key": "c-key", "base-url": "https://api.example.com"]]),
            (["vertex-api-key"], [["api-key": "v-key", "base-url": "https://api.example.com"]]),
        ]
        for (path, value) in edits { try assertSurvives(path, value) }
    }

    func testRemovingASettingSurvives() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit { $0["proxy-url"] = "http://127.0.0.1:9" }
        try session.regenerate()
        try session.edit { $0["proxy-url"] = nil }
        try session.regenerate()
        XCTAssertNil(session.runtime["proxy-url"])
        try session.edit { $0["request-retry"] = nil }
        try session.regenerate()
        XCTAssertNil(session.runtime["request-retry"], "also when the bundled settings have it")
    }

    func testAccessKeysAreKeptWithoutTheAppsOwn() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        XCTAssertEqual(Set(ConfigComposer.stringArray(session.runtime["api-keys"])), ["config-key", "local-key", "viberouter"])
        try session.edit { $0["api-keys"] = ["local-key", "viberouter", "config-key", "laptop-key"] }
        try session.regenerate()
        XCTAssertEqual(ConfigComposer.stringArray(session.store.overlay["api-keys"]), ["config-key", "laptop-key"])

        // The console removes a key, including one VibeRouter needs; only the user's stays removed.
        try session.edit { $0["api-keys"] = ["laptop-key"] }
        try session.regenerate()
        XCTAssertEqual(Set(ConfigComposer.stringArray(session.runtime["api-keys"])), ["laptop-key", "local-key", "viberouter"])

        // The shared key is turned off and the local one replaced: neither may come back as a user key.
        session.inputs.ownAccessKeys = ["new-local-key"]
        session.inputs.localAPIKey = "new-local-key"
        try session.edit { $0["api-keys"] = ["laptop-key", "local-key", "viberouter", "phone-key"] }
        try session.regenerate()
        XCTAssertEqual(Set(ConfigComposer.stringArray(session.runtime["api-keys"])), ["laptop-key", "phone-key", "new-local-key"])
    }

    func testClaudeKeysAreKeptWithoutTheKiroBridge() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit {
            $0["claude-api-key"] = ConfigComposer.stringKeyedDictionaryArray($0["claude-api-key"]) + [["api-key": "sk-user", "base-url": "https://api.example.com"]]
        }
        try session.regenerate()
        XCTAssertEqual(ConfigComposer.stringKeyedDictionaryArray(session.store.overlay["claude-api-key"]).map { $0["api-key"] as? String }, ["sk-user"])
        XCTAssertEqual(ConfigComposer.stringKeyedDictionaryArray(session.runtime["claude-api-key"]).count, 2)
        session.inputs.kiroModelIDs = []
        try session.regenerate()
        XCTAssertEqual(ConfigComposer.stringKeyedDictionaryArray(session.runtime["claude-api-key"]).map { $0["api-key"] as? String }, ["sk-user"])
    }

    func testProviderEditsSurviveWithoutStoredKeys() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit { root in
            var entries = ConfigComposer.stringKeyedDictionaryArray(root["openai-compatibility"])
            for index in entries.indices where entries[index]["name"] as? String == "example-ai" {
                entries[index]["base-url"] = "https://new.example.com/v1"
                entries[index]["models"] = [["name": "m1", "alias": "m1"], ["name": "m3", "alias": "m3"]]
                entries[index]["api-key-entries"] = [["api-key": "stored-key-1"], ["api-key": "console-key"]]
            }
            entries.removeAll { $0["name"] as? String == "other-ai" }
            entries.append(["name": "local-ai", "base-url": "http://127.0.0.1:1234/v1", "models": [["name": "llama", "alias": "llama"]]])
            root["openai-compatibility"] = entries
        }
        try session.regenerate()
        XCTAssertEqual(session.removed.map(\.key), ["stored-key-2"], "the app is told to turn this key off")
        session.inputs.customProviderAuthRecords[1] = ConfigProviderAuthRecord(providerID: "example-ai", apiKey: "stored-key-2", isDisabled: true)
        for _ in 1...2 {
            try session.regenerate()
            let entries = ConfigComposer.stringKeyedDictionaryArray(session.runtime["openai-compatibility"])
            XCTAssertEqual(Set(entries.compactMap { $0["name"] as? String }), ["example-ai", "local-ai"])
            let example = entries.first { $0["name"] as? String == "example-ai" } ?? [:]
            XCTAssertEqual(example["base-url"] as? String, "https://new.example.com/v1")
            XCTAssertEqual(Set(ConfigComposer.stringKeyedDictionaryArray(example["models"]).compactMap { $0["name"] as? String }), ["m1", "m3"])
            XCTAssertEqual(Set(ConfigComposer.stringKeyedDictionaryArray(example["api-key-entries"]).compactMap { $0["api-key"] as? String }), ["stored-key-1", "console-key"])
        }
        let saved = try String(contentsOf: session.store.directory.appendingPathComponent(ConsoleSettings.overlayFilename), encoding: .utf8)
        for key in ["stored-key-1", "stored-key-2", "local-key", "viberouter", "management-key", "kiro/auto"] {
            XCTAssertFalse(saved.contains(key), "\(key) was added by the app")
        }
        let baseline = try String(contentsOf: session.store.directory.appendingPathComponent(ConsoleSettings.baselineFilename), encoding: .utf8)
        for key in ["stored-key-1", "local-key", "management-key", "inline-key", "config-key"] { XCTAssertFalse(baseline.contains(key), "\(key) is only kept as a hash") }
    }

    func testADisabledProviderIsNotSavedAsAConsoleEdit() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit { Self.set(["*", "codex-old"], at: ["oauth-excluded-models", "codex"], in: &$0) }
        try session.regenerate()
        session.inputs.disabledOAuthProviderKeys = []
        try session.regenerate()
        XCTAssertEqual(text(Self.get(["oauth-excluded-models", "codex"], in: session.runtime)), #"["codex-old"]"#)
    }

    func testAppSettingsCannotBeChangedByTheConsole() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit {
            $0["port"] = 9999
            $0["host"] = "0.0.0.0"
            $0["remote-management"] = ["allow-remote": true, "secret-key": "", "disable-auth": true]
        }
        try session.regenerate()
        XCTAssertTrue(session.store.overlay.isEmpty)
        XCTAssertEqual(session.runtime["port"] as? Int, 8318)
        XCTAssertEqual(text(Self.get(["remote-management", "secret-key"], in: session.runtime)), #""management-key""#)
    }

    func testTheBackendsOwnRewriteIsNotAnEdit() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        // It fills in empty fields and hashes the management key when it saves.
        try session.edit {
            Self.set("$2a$10$hash", at: ["remote-management", "secret-key"], in: &$0)
            $0["proxy-url"] = ""
            $0["commercial-mode"] = false
            $0["codex-api-key"] = [Any]()
            Self.set(false, at: ["quota-exceeded", "switch-project"], in: &$0)
        }
        try session.regenerate()
        XCTAssertTrue(session.store.overlay.isEmpty, text(session.store.overlay))
    }

    func testBundledSettingsNameTheBackendsNonZeroDefaults() throws {
        // `swift test` runs in src, the script in the folder above it.
        let bundled = try XCTUnwrap(["Sources", "src/Sources"].lazy
            .compactMap { ConsoleSettings.load(URL(fileURLWithPath: "\($0)/Resources/config.yaml")) }.first)
        XCTAssertEqual(bundled["error-logs-max-files"] as? Int, 10)
        XCTAssertEqual(bundled["redis-usage-queue-retention-seconds"] as? Int, 60)
        XCTAssertTrue(ConfigComposer.unreadKeys.isDisjoint(with: bundled.keys))
    }

    func testTheFirstStartAfterAnUpgradeKeepsConsoleEdits() throws {
        var session = Session()
        defer { session.cleanUp() }
        try session.regenerate()
        try session.edit {
            $0["debug"] = true
            $0["api-keys"] = ["viberouter", "config-key", "phone-key"]
            var entries = ConfigComposer.stringKeyedDictionaryArray($0["openai-compatibility"])
            entries.append(["name": "local-ai", "base-url": "http://127.0.0.1:1234/v1", "models": [["name": "llama", "alias": "llama"]]])
            $0["openai-compatibility"] = entries
        }
        // Older versions kept no record of what they wrote.
        try FileManager.default.removeItem(at: session.store.directory.appendingPathComponent(ConsoleSettings.baselineFilename))
        try session.regenerate()
        XCTAssertEqual(session.runtime["debug"] as? Bool, true)
        XCTAssertEqual(Set(ConfigComposer.stringArray(session.runtime["api-keys"])), ["config-key", "phone-key", "local-key", "viberouter"])
        XCTAssertEqual(ConfigComposer.stringKeyedDictionaryArray(session.store.overlay["openai-compatibility"]).map { $0["name"] as? String }, ["local-ai"])
    }
}
