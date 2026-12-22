import XCTest
@testable import CLIProxyMenuBar

final class ClaudeProtocolTests: XCTestCase {
    private var enabledCatalog: [[String: Any]] {
        ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "kiro/claude-opus-5.5", "gpt-6.1-sol"]
            .map { ["id": $0, "providers": [$0.hasPrefix("kiro/") ? "kiro" : "claude"]] }
    }

    func testClaudePickerUsesEveryEnabledTextModelAndUpdatesFamilyAliases() throws {
        let root: [String: Any] = ["model": "gpt-6.1-sol", "permissions": ["keep": true],
            "env": ["KEEP": "value", "ANTHROPIC_DEFAULT_HAIKU_MODEL": "claude-haiku-4-5-20251001"],
            "modelPicker": ["replaceBuiltInOptions": true, "options": [["model": "disabled-model"]]]]
        let catalog = enabledCatalog + [["id": "gpt-image-2", "type": "openai-image"]]
        let updated = try XCTUnwrap(CLIHarnessAutoconfigure.refreshedClaudePicker(root: root, catalog: catalog))
        let options = (updated["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]] ?? []
        XCTAssertEqual(Set(options.compactMap { $0["model"] as? String }), Set(enabledCatalog.compactMap { $0["id"] as? String }))
        let env = try XCTUnwrap(updated["env"] as? [String: Any])
        for family in ["OPUS", "SONNET", "HAIKU"] {
            XCTAssertEqual(env["ANTHROPIC_DEFAULT_\(family)_MODEL"] as? String, "claude-\(family.lowercased())-5-5")
        }
        XCTAssertEqual(env["KEEP"] as? String, "value")
        // The user's choice stays while it is offered, and is listed first.
        XCTAssertEqual(updated["model"] as? String, "gpt-6.1-sol")
        XCTAssertEqual(options.first?["model"] as? String, "gpt-6.1-sol")
        // Without a choice, or when it is gone, Kiro Opus 5.5 is the default.
        for root in [[:], ["model": "gone-model"]] {
            XCTAssertEqual(CLIHarnessAutoconfigure.refreshedClaudePicker(root: root, catalog: catalog)?["model"] as? String, "kiro/claude-opus-5.5")
        }
        XCTAssertEqual(updated["permissions"] as? [String: Bool], ["keep": true])
    }

    func testFamilyShortcutsUseTheNewestVersionOnOffer() {
        func opus(_ ids: [String]) -> String? {
            CLIHarnessAutoconfigure.claudeModelAliases(catalog: ids.map { ["id": $0] })["ANTHROPIC_DEFAULT_OPUS_MODEL"]
        }
        XCTAssertEqual(opus(["claude-opus-5-5", "claude-opus-5-6", "claude-opus-4-20250514", "claude-opus-5"]), "claude-opus-5-6")
        XCTAssertEqual(opus(["claude-opus-5-5", "claude-opus-10-1"]), "claude-opus-10-1")
        XCTAssertEqual(opus(["kiro/claude-opus-5.5", "claude-opus-5-5"]), "claude-opus-5-5")
        XCTAssertEqual(opus(["kiro/claude-opus-5.5", "claude-opus-4-8"]), "kiro/claude-opus-5.5")
        XCTAssertNil(opus(["claude-opus-5-6-thinking", "experientiallabs/claude-opus-5.6", "claude-sonnet-5-6"]))
    }

    func testClaudeDefaultKeepsValidChoiceWithoutKiroOpus() throws {
        let catalog = enabledCatalog.filter { $0["id"] as? String != "kiro/claude-opus-5.5" }
        let kept = try XCTUnwrap(CLIHarnessAutoconfigure.refreshedClaudePicker(root: ["model": "claude-opus-5-5"], catalog: catalog))
        XCTAssertEqual(kept["model"] as? String, "claude-opus-5-5")
        let replaced = try XCTUnwrap(CLIHarnessAutoconfigure.refreshedClaudePicker(root: ["model": "gone-model"], catalog: catalog))
        XCTAssertEqual(replaced["model"] as? String, "gpt-6.1-sol")
    }

    func testKiroFallbackPublishesReadableOpusAndSonnet55PickerEntries() throws {
        let ids = ["kiro/claude-opus-5.5", "kiro/claude-sonnet-5.5"]
        let fallbackIDs = KiroDirectProvider.fallbackModels.map { KiroDirectProvider.modelPrefix + $0.id }
        XCTAssertTrue(ids.allSatisfy(fallbackIDs.contains))
        // The backend bridge returns raw IDs and identifies its credential as Claude.
        let catalog: [[String: Any]] = ids.map { ["id": $0, "display_name": $0, "providers": ["claude"]] }
        let updated = try XCTUnwrap(CLIHarnessAutoconfigure.refreshedClaudePicker(root: [:], catalog: catalog))
        let options = try XCTUnwrap((updated["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]])
        XCTAssertEqual(options.compactMap { $0["model"] as? String }, ids)
        XCTAssertEqual(options.compactMap { $0["label"] as? String }, [
            "[VibeRouter] [Kiro] Claude Opus 5.5", "[VibeRouter] [Kiro] Claude Sonnet 5.5",
        ])
        let aliases = try XCTUnwrap(updated["env"] as? [String: String])
        XCTAssertEqual(aliases["ANTHROPIC_DEFAULT_OPUS_MODEL"], ids[0])
        XCTAssertEqual(aliases["ANTHROPIC_DEFAULT_SONNET_MODEL"], ids[1])
        XCTAssertEqual(ModelProviderLabel.tag(ModelProviderLabel.tag(catalog[0]))["display_name"] as? String,
                       options[0]["label"] as? String)
    }

    func testManagedHarnessCatalogsStayInSyncAndPreserveUnrelatedSettings() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ relative: String, _ root: [String: Any]) throws {
            let url = home.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: root).write(to: url)
        }
        func read(_ relative: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(relative))) as? [String: Any])
        }
        try write(".claude/settings.viberouter.json", ["env": ["ANTHROPIC_BASE_URL": "http://127.0.0.1:8317", "KEEP": "value"]])
        try write(".config/opencode/opencode.json", ["provider": [
            "other": ["models": ["personal": [:]]],
            "viberouter": ["options": ["baseURL": "http://127.0.0.1:8317/v1", "apiKey": "fixture"], "models": ["disabled-model": [:]]]]])
        try write(".factory/config.json", ["custom_models": [
            ["model_display_name": "Personal", "model": "personal"],
            ["model_display_name": "VP: old", "model": "disabled-model", "base_url": "http://127.0.0.1:8317", "api_key": "fixture"]]])
        try write(".gemini/settings.json", ["env": ["GEMINI_API_BASE": "http://127.0.0.1:8317/v1"],
            "modelConfigs": ["customAliases": ["personal": ["modelConfig": ["model": "personal"]],
                                               "viberouter/disabled-model": ["modelConfig": ["model": "disabled-model"]]]]])
        let codex = home.appendingPathComponent(".codex/viberouter.config.toml")
        try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "model_provider = \"viberouter\"\n".write(to: codex, atomically: true, encoding: .utf8)
        XCTAssertTrue(CLIHarnessAutoconfigure.refreshManagedModelPickers(home: home, catalog: enabledCatalog))
        let expected = Set(enabledCatalog.compactMap { $0["id"] as? String })
        let claude = try read(".claude/settings.viberouter.json")
        let options = (claude["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]] ?? []
        XCTAssertEqual(Set(options.compactMap { $0["model"] as? String }), expected)
        let providers = try XCTUnwrap(try read(".config/opencode/opencode.json")["provider"] as? [String: [String: Any]])
        XCTAssertNotNil(providers["other"])
        XCTAssertEqual(Set((providers["viberouter"]?["models"] as? [String: Any] ?? [:]).keys), expected)
        let factory = try XCTUnwrap(try read(".factory/config.json")["custom_models"] as? [[String: Any]])
        XCTAssertTrue(factory.contains { $0["model"] as? String == "personal" })
        XCTAssertEqual(Set(factory.filter { ($0["model_display_name"] as? String)?.hasPrefix("VibeRouter: [") == true }.compactMap { $0["model"] as? String }), expected)
        let codexModels = try XCTUnwrap(try read(".codex/viberouter-models.json")["models"] as? [[String: Any]])
        XCTAssertEqual(Set(codexModels.compactMap { $0["slug"] as? String }), expected)
        func aliases(_ file: String) throws -> [String: Any] {
            (try read(file)["modelConfigs"] as? [String: Any])?["customAliases"] as? [String: Any] ?? [:]
        }
        XCTAssertEqual(Set(try aliases(".gemini/settings.json").keys), ["personal"])
        XCTAssertEqual(Set(try aliases(".gemini-viberouter/.gemini/settings.json").keys.filter { $0.hasPrefix("viberouter/") }), Set(expected.map { "viberouter/" + $0 }))
        // Turning every model off is a successful empty catalog, not a failed fetch.
        XCTAssertTrue(CLIHarnessAutoconfigure.refreshManagedModelPickers(home: home, catalog: []))
        let empty = try read(".claude/settings.viberouter.json")
        XCTAssertTrue(((empty["modelPicker"] as? [String: Any])?["options"] as? [[String: Any]] ?? []).isEmpty)
        XCTAssertNil((empty["env"] as? [String: Any])?["ANTHROPIC_DEFAULT_HAIKU_MODEL"])
        let custom = try XCTUnwrap(try read(".factory/config.json")["custom_models"] as? [[String: Any]])
        XCTAssertEqual(custom.count, 1)
        XCTAssertEqual(custom.first?["model"] as? String, "personal")
    }

    func testT3InstancesRoutedThroughTheProxyFollowTheLiveCatalog() throws {
        let root: [String: Any] = [
            "keep": true,
            "providerInstances": [
                "viberouter": [
                    "driver": "claudeAgent",
                    "environment": [["name": "ANTHROPIC_BASE_URL", "value": "http://127.0.0.1:8317", "sensitive": false]],
                    "config": ["homePath": "/tmp/x", "customModels": [["slug": "gpt-6-astra", "name": "stale"]]],
                ],
                "router-codex": [
                    "driver": "codex",
                    "environment": [["name": "OPENAI_BASE_URL", "value": "http://localhost:8317/v1"]],
                    "config": [:],
                ],
                "claudeAgent": ["driver": "claudeAgent", "config": ["customModels": [["slug": "mine", "name": "Mine"]]]],
                "elsewhere": ["driver": "codex", "environment": [["name": "OPENAI_BASE_URL", "value": "http://127.0.0.1:9999/v1"]]],
            ],
        ]
        let catalog: [[String: Any]] = [
            ["id": "gpt-6.3-astra", "display_name": "GPT 6.3 Astra", "owned_by": "openai"],
            ["id": "claude-opus-5-5", "providers": ["claude"]],
            ["id": "gpt-image-2", "type": "openai-image"],
        ]
        let updated = try XCTUnwrap(CLIHarnessAutoconfigure.refreshedT3Settings(root: root, catalog: catalog, proxyPort: 8317))
        let instances = try XCTUnwrap(updated["providerInstances"] as? [String: [String: Any]])
        let expected = [["slug": "claude-opus-5-5", "name": "[Anthropic (Claude Code)] claude-opus-5-5"],
                        ["slug": "gpt-6.3-astra", "name": "[OpenAI] GPT 6.3 Astra"]]
        for id in ["viberouter", "router-codex"] {
            XCTAssertEqual((instances[id]?["config"] as? [String: Any])?["customModels"] as? [[String: String]], expected)
        }
        XCTAssertEqual((instances["viberouter"]?["config"] as? [String: Any])?["homePath"] as? String, "/tmp/x")
        XCTAssertEqual((instances["claudeAgent"]?["config"] as? [String: Any])?["customModels"] as? [[String: String]], [["slug": "mine", "name": "Mine"]])
        XCTAssertNil(instances["elsewhere"]?["config"])
        XCTAssertEqual(updated["keep"] as? Bool, true)
        XCTAssertNil(CLIHarnessAutoconfigure.refreshedT3Settings(root: ["providerInstances": ["claudeAgent": [:]]], catalog: catalog, proxyPort: 8317))
    }

    func testT3EntriesCarryReasoningForTheirDriver() throws {
        let native: [String: [String: Any]] = ["gpt-6.3-astra": [
            "supported_reasoning_levels": ["low", "high", "ultra"].map { ["effort": $0, "description": $0] },
            "default_reasoning_level": "high",
        ]]
        let entry: [String: Any] = ["id": "gpt-6.3-astra", "providers": ["codex"]]
        for (driver, key) in [("claudeAgent", "effort"), ("codex", "reasoningEffort")] {
            let caps = try XCTUnwrap(CLIHarnessAutoconfigure.t3Capabilities(for: entry, driver: driver, nativeModels: native))
            let descriptor = try XCTUnwrap((caps["optionDescriptors"] as? [[String: Any]])?.first)
            XCTAssertEqual(descriptor["id"] as? String, key)
            let options = try XCTUnwrap(descriptor["options"] as? [[String: Any]])
            XCTAssertEqual(options.map { $0["id"] as? String }, ["low", "high"])
            XCTAssertEqual(options.first { $0["isDefault"] as? Bool == true }?["id"] as? String, "high")
        }
        XCTAssertNil(CLIHarnessAutoconfigure.t3Capabilities(for: ["id": "kiro/glm-5"], driver: "claudeAgent", nativeModels: native))
    }

    func testRoutesThatForwardEffortGetAReasoningLevel() {
        let native: [String: [String: Any]] = ["gpt-6.3-astra": [
            "supported_reasoning_levels": ["low", "high", "ultra"].map { ["effort": $0, "description": $0] },
            "default_reasoning_level": "low", "context_window": 272_000,
        ]]
        let gpt: [String: Any] = ["id": "gpt-6.3-astra", "providers": ["codex"]]
        let kiroOpus: [String: Any] = ["id": "kiro/claude-opus-5.5", "providers": ["claude"]]
        XCTAssertEqual(CLIHarnessAutoconfigure.claudeBehavesAs(for: kiroOpus, nativeModels: [:]), "claude-opus-5-5")
        XCTAssertEqual(CLIHarnessAutoconfigure.claudeBehavesAs(for: gpt, nativeModels: native), "claude-opus-5-5")
        for id in ["kiro/claude-haiku-4.5", "kiro/glm-5", "claude-opus-5-5"] {
            XCTAssertNil(CLIHarnessAutoconfigure.claudeBehavesAs(for: ["id": id, "providers": ["claude"]], nativeModels: native))
        }
        XCTAssertNil(CLIHarnessAutoconfigure.claudeBehavesAs(for: ["id": "gpt-6.3-astra", "providers": ["experientiallabs"]], nativeModels: native))
        let entries = CLIHarnessAutoconfigure.codexModelEntries(catalog: [gpt, kiroOpus], nativeModels: native)
        XCTAssertEqual((entries[0]["supported_reasoning_levels"] as? [[String: String]])?.map { $0["effort"]! }, ["low", "high"])
        XCTAssertEqual(entries[0]["default_reasoning_level"] as? String, "low")
        XCTAssertEqual(entries[0]["context_window"] as? Int, 272_000)
        XCTAssertEqual((entries[1]["supported_reasoning_levels"] as? [[String: String]])?.map { $0["effort"]! },
                       ["low", "medium", "high", "xhigh", "max"])
    }

    func testCatalogRefreshDoesNotConnectANativeHarnessToVibeRouter() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        XCTAssertTrue(CLIHarnessAutoconfigure.refreshManagedModelPickers(home: home, catalog: enabledCatalog))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }

    func testLauncherUsesLocalAutoClassifierAndPreservesServerReviewOptIn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appendingPathComponent("claude-viberouter")
        try ToolLauncher.claude.script.write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try #"{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:8317","ANTHROPIC_AUTH_TOKEN":"fixture"}}"#
            .write(to: directory.appendingPathComponent(".claude/settings.viberouter.json"), atomically: true, encoding: .utf8)
        for (name, contents) in [
            "curl": "#!/bin/bash\nprintf 200\n",
            "viberouter": "#!/bin/bash\nprintf '%s\\n' \"$*\" >> \"$HOME/refresh-calls\"\n",
            "claude": "#!/bin/bash\nprintf 'server=%s\\nconfig=%s\\n' \"$CLAUDE_CODE_AUTO_MODE_SERVER\" \"$CLAUDE_CONFIG_DIR\"\nprintf '<%s>\\n' \"$@\"\n",
        ] {
            let executable = directory.appendingPathComponent(name)
            try contents.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        for value: String? in [nil, "", "0", "1"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [launcher.path, "--permission-mode", "auto", "-p", "argument with spaces"]
            process.environment = ["HOME": directory.path, "PATH": "\(directory.path):/usr/bin:/bin", "VIBEROUTER_CLI": directory.appendingPathComponent("viberouter").path]
            if let value { process.environment?["CLAUDE_CODE_AUTO_MODE_SERVER"] = value }
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            let refreshCalls = try String(contentsOf: directory.appendingPathComponent("refresh-calls"), encoding: .utf8)
            XCTAssertTrue(refreshCalls.contains("harness refresh --json"))
            XCTAssertTrue(text.contains("server=\(value == "1" ? "1" : "0")\n"))
            XCTAssertTrue(text.contains("config=\(directory.path)/.claude-viberouter\n"))
            XCTAssertTrue(text.contains("<--settings>\n<\(directory.path)/.claude/settings.viberouter.json>\n<--permission-mode>\n<auto>\n<-p>\n<argument with spaces>\n"))
        }
    }

    func testNativeClaudeAndSafeguardRequestsBypassBodyTransforms() {
        XCTAssertTrue(ThinkingProxy.preservesClaudeProtocol(body: "{}", headers: [("User-Agent", "claude-cli/2.1.295")]))
        XCTAssertTrue(ThinkingProxy.preservesClaudeProtocol(body: "{}", headers: [("user-agent", "claude-code/2.1.295")]))
        XCTAssertTrue(ThinkingProxy.preservesClaudeProtocol(body: #"{"safeguards":[],"unknown_field":true}"#, headers: []))
        XCTAssertFalse(ThinkingProxy.preservesClaudeProtocol(body: #"{"messages":[]}"#, headers: []))
    }

    func testRuntimeConfigForwardsClaudeQuotaAndRetryHeaders() {
        let config = ConfigComposer.composeRuntimeConfig(
            baseRoot: ["passthrough-headers": false], reservedCustomProviderKeys: [], disabledCustomProviderIDs: [],
            disabledOAuthProviderKeys: [], zaiAPIKeys: [], customProviderAuthRecords: [], includeManagedZAIProvider: false
        )
        XCTAssertEqual(config["passthrough-headers"] as? Bool, true)
        XCTAssertEqual(config["disable-auth-refresh"] as? Bool, true, "only the app renews logins")
    }
}
