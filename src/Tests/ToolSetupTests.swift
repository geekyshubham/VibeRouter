import XCTest
@testable import CLIProxyMenuBar

final class ToolSetupTests: XCTestCase {
    private typealias Setup = CLIHarnessAutoconfigure

    private let catalog: [[String: Any]] = [
        ["id": "gpt-6.1-sol", "providers": ["codex"]],
        ["id": "claude-opus-5-5", "providers": ["claude"]],
        ["id": "gemini-3-pro", "providers": ["gemini"]],
    ]

    private func withHome(_ body: (Home) throws -> Void) throws {
        let home = Home(url: FileManager.default.temporaryDirectory.appendingPathComponent("tool-setup-" + UUID().uuidString))
        try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home.url) }
        try body(home)
    }

    private struct Home {
        let url: URL
        func file(_ path: String) -> URL { url.appendingPathComponent(path) }
        func write(_ path: String, _ text: String) throws {
            try FileManager.default.createDirectory(at: file(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file(path), atomically: true, encoding: .utf8)
        }
        func text(_ path: String) -> String? { try? String(contentsOf: file(path), encoding: .utf8) }
        func json(_ path: String) -> [String: Any] {
            text(path).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: [.json5Allowed]) as? [String: Any] } ?? [:]
        }
        func mode(_ path: String) -> Int? { (try? FileManager.default.attributesOfItem(atPath: file(path).path))?[.posixPermissions] as? Int }
        var key: String { Setup.apiKey(home: url) }
    }

    private func connect(_ kind: CLIHarness.Kind, _ home: Home, port: Int = 8317, codex: URL? = nil) throws -> String {
        try Setup.autoconfigure(kind, proxyPort: port, home: home.url, catalog: catalog, codex: codex)
    }

    private func refresh(_ home: Home, port: Int = 8317, idle: Bool = true) -> Bool {
        Setup.refreshManagedModelPickers(proxyPort: port, home: home.url, catalog: catalog, t3SessionsIdle: { idle })
    }

    /// Stands in for a codex that accepts everything, where the test is not about Codex itself.
    private let anyCodex = URL(fileURLWithPath: "/usr/bin/true")

    // MARK: Codex

    private func run(_ codex: URL, home: Home, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = codex
        process.arguments = arguments
        process.environment = ["HOME": home.url.path, "CODEX_HOME": home.file(".codex").path,
                               "PATH": codex.deletingLastPathComponent().path + ":/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    func testInstalledCodexLoadsTheProfileAndKeepsItsOwnDefault() throws {
        guard let codex = ToolLocator.executable(["codex"]) else { throw XCTSkip("codex is not installed") }
        try withHome { home in
            let own = "model = \"gpt-5.5\"\n\n[mcp_servers.demo]\ncommand = \"true\"\n"
            try home.write(".codex/config.toml", own)
            let message = try connect(.codex, home, codex: codex)
            XCTAssertTrue(message.contains("codex --profile viberouter"), message)
            XCTAssertEqual(home.text(".codex/config.toml"), own)
            XCTAssertEqual(home.mode(".codex/viberouter.config.toml"), 0o600)

            // Both only load settings; nothing is sent.
            let routed = try run(codex, home: home, ["--profile", "viberouter", "mcp", "list"])
            XCTAssertEqual(routed.status, 0, routed.output)
            let models = try run(codex, home: home, ["debug", "models"])
            XCTAssertEqual(models.status, 0, models.output)

            // A profile Codex cannot load is reported and taken out again.
            try home.write(".codex/config.toml", "model_provider = [\n")
            try Setup.disconnect(.codex, home: home.url)
            var refused = false
            do { _ = try connect(.codex, home, codex: codex) } catch Setup.AutoconfigureError.codexRejected { refused = true }
            XCTAssertTrue(refused)
            XCTAssertNil(home.text(".codex/viberouter.config.toml"))
        }
    }

    func testCodexSetupFromAnOlderVersionIsRepairedOnRefresh() throws {
        try withHome { home in
            let before = "model_provider = \"work\"\n\n[model_providers.work]\nbase_url = \"https://gateway.example.com/v1\"\n"
            try home.write(".codex/config.toml.viberouter-bak", before)
            try home.write(".codex/config.toml", """
            model_provider = "viberouter"

            [model_providers.work]
            base_url = "https://gateway.example.com/v1"

            [mcp_servers.demo]
            args = [
              "[not.a.table]",
            ]

            # --- VibeRouter (auto-configured) ---
            model_provider = "viberouter"

            [model_providers.viberouter]
            name = "VibeRouter"
            base_url = "http://127.0.0.1:8317/v1"
            wire_api = "chat"
            env_key = "VIBEROUTER_API_KEY"

            # mine
            [tui]
            theme = "dark"
            """)
            try home.write(".codex/viberouter.env", "export VIBEROUTER_API_KEY=\"viberouter\"\n")
            XCTAssertTrue(refresh(home))
            XCTAssertEqual(home.text(".codex/config.toml"), """
            model_provider = "work"

            [model_providers.work]
            base_url = "https://gateway.example.com/v1"

            [mcp_servers.demo]
            args = [
              "[not.a.table]",
            ]


            # mine
            [tui]
            theme = "dark"
            """)
            XCTAssertNil(home.text(".codex/viberouter.env"))
            let profile = TOMLDocument(try XCTUnwrap(home.text(".codex/viberouter.config.toml")))
            XCTAssertEqual(profile.string("model_provider"), "viberouter")
            XCTAssertEqual(profile.string("wire_api", in: ["model_providers", "viberouter"]), "responses")
            XCTAssertEqual(profile.string("experimental_bearer_token", in: ["model_providers", "viberouter"]), home.key)
        }
    }

    func testCodexProviderTheUserRepairedIsLeftAloneOnRefresh() throws {
        try withHome { home in
            let own = "model_provider = \"viberouter\"\n[model_providers.viberouter]\nbase_url = \"http://127.0.0.1:8317/v1\"\nwire_api = \"responses\"\n"
            try home.write(".codex/config.toml", own)
            XCTAssertTrue(refresh(home))
            XCTAssertEqual(home.text(".codex/config.toml"), own)
            XCTAssertNil(home.text(".codex/viberouter.config.toml"))
        }
    }

    func testCodexKeepsTheModelTheUserPickedInTheProfile() throws {
        try withHome { home in
            _ = try connect(.codex, home, codex: anyCodex)
            var profile = TOMLDocument(try XCTUnwrap(home.text(".codex/viberouter.config.toml")))
            XCTAssertEqual(profile.string("model"), "gpt-6.1-sol")
            profile.set("model", to: "claude-opus-5-5")
            profile.set("theme", to: "dark", in: ["tui"])
            try home.write(".codex/viberouter.config.toml", profile.text)
            XCTAssertTrue(refresh(home))
            let after = TOMLDocument(try XCTUnwrap(home.text(".codex/viberouter.config.toml")))
            XCTAssertEqual(after.string("model"), "claude-opus-5-5")
            XCTAssertEqual(after.string("theme", in: ["tui"]), "dark")
        }
    }

    // MARK: Claude Code

    func testCompanyGatewayAndAPIKeySettingsSurviveConnectAndDisconnect() throws {
        for env in [
            #""ANTHROPIC_BASE_URL": "https://gateway.example.com", "ANTHROPIC_AUTH_TOKEN": "company", "ANTHROPIC_MODEL": "claude-opus-5-5""#,
            #""ANTHROPIC_API_KEY": "sk-ant-example""#,
            // Another gateway on this Mac, on its own port.
            #""ANTHROPIC_BASE_URL": "http://localhost:4000", "ANTHROPIC_AUTH_TOKEN": "local""#,
        ] {
            try withHome { home in
                let own = "{\n  \"env\": { \(env) },\n  \"theme\": \"dark\"\n}\n"
                try home.write(".claude/settings.json", own)
                _ = try connect(.claudeCode, home)
                XCTAssertEqual(home.text(".claude/settings.json"), own)
                try Setup.disconnect(.claudeCode, home: home.url)
                XCTAssertEqual(home.text(".claude/settings.json"), own)
            }
        }
    }

    func testOwnProxySettingsLeaveTheMainClaudeSettings() throws {
        try withHome { home in
            try home.write(".claude/settings.json", """
            {"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:8317", "ANTHROPIC_AUTH_TOKEN": "viberouter",
                     "ANTHROPIC_API_KEY": "sk-ant-example", "API_TIMEOUT_MS": "5"}}
            """)
            _ = try connect(.claudeCode, home)
            XCTAssertEqual(home.json(".claude/settings.json")["env"] as? [String: String],
                           ["ANTHROPIC_API_KEY": "sk-ant-example", "API_TIMEOUT_MS": "5"])
        }
    }

    func testClaudeConnectKeepsUserChoicesAndDisconnectRemovesOnlyOurs() throws {
        try withHome { home in
            let path = ".claude/settings.viberouter.json"
            try home.write(path, #"{"model": "gemini-3-pro", "permissions": {"allow": ["Bash"]}, "env": {"MINE": "1"}}"#)
            let message = try connect(.claudeCode, home)
            XCTAssertTrue(message.contains("~/bin/claude-viberouter"), message)
            XCTAssertEqual(home.json(path)["model"] as? String, "gemini-3-pro")
            XCTAssertEqual((home.json(path)["env"] as? [String: String])?["ANTHROPIC_AUTH_TOKEN"], home.key)
            XCTAssertEqual(home.mode(path), 0o600)
            for launcher in ["bin", ".local/bin"].map({ $0 + "/claude-viberouter" }) {
                XCTAssertEqual(home.mode(launcher), 0o755)
                XCTAssertFalse(try XCTUnwrap(home.text(launcher)).contains(home.key))
            }
            try Setup.disconnect(.claudeCode, home: home.url)
            XCTAssertEqual(home.json(path) as NSDictionary, ["permissions": ["allow": ["Bash"]], "env": ["MINE": "1"]] as NSDictionary)
            XCTAssertNil(home.text("bin/claude-viberouter"))
            XCTAssertFalse(Setup.isConnected(.claudeCode, home: home.url))
        }
    }

    func testALauncherTheUserWroteIsNotReplacedOrRemoved() throws {
        try withHome { home in
            try home.write("bin/claude-viberouter", "#!/bin/sh\necho mine\n")
            _ = try connect(.claudeCode, home)
            try Setup.disconnect(.claudeCode, home: home.url)
            XCTAssertEqual(home.text("bin/claude-viberouter"), "#!/bin/sh\necho mine\n")
            XCTAssertNil(home.text(".local/bin/claude-viberouter"))
        }
    }

    // MARK: OpenCode

    func testOpenCodeConfigWithCommentsComesBackByteForByte() throws {
        let configs = [
            """
            {
              // my models
              "provider": {
                "other": { "name": "Mine" }, /* keep */
              },
              "enabled_providers": ["other"],
              "theme": "dark", // trailing
            }

            """,
            "{\n\t\"$schema\": \"https://opencode.ai/config.json\"\n}\n",
            "{}\n",
        ]
        for own in configs {
            try withHome { home in
                let path = ".config/opencode/opencode.jsonc"
                try home.write(path, own)
                _ = try connect(.openCode, home)
                let provider = (home.json(path)["provider"] as? [String: Any])?["viberouter"] as? [String: Any]
                XCTAssertEqual((provider?["options"] as? [String: String])?["apiKey"], home.key)
                XCTAssertEqual(home.json(path)["model"] as? String, "viberouter/claude-opus-5-5")
                XCTAssertEqual(home.mode(path), 0o600)
                XCTAssertTrue(try XCTUnwrap(home.text(path)).contains("// my models") == own.contains("// my models"))
                XCTAssertNil(home.text(".config/opencode/opencode.json"))
                try Setup.disconnect(.openCode, home: home.url)
                XCTAssertEqual(home.json(path) as NSDictionary, (try JSONCDocument(own).root ?? [:]) as NSDictionary)
                if own != "{}\n", !own.contains("enabled_providers") { XCTAssertEqual(home.text(path), own) }
                XCTAssertTrue(try XCTUnwrap(home.text(path)).contains("/* keep */") == own.contains("/* keep */"))
            }
        }
    }

    func testOpenCodeEditsMadeAfterConnectingStayAndTheirOwnModelIsKept() throws {
        try withHome { home in
            let path = ".config/opencode/opencode.json"
            try home.write(path, #"{"model": "anthropic/claude-opus-5-5"}"#)
            _ = try connect(.openCode, home)
            var document = try JSONCDocument(try XCTUnwrap(home.text(path)))
            XCTAssertEqual(document.value(["model"]) as? String, "anthropic/claude-opus-5-5")
            try document.set(["ask"], at: ["permission", "edit"])
            try home.write(path, document.text)
            try Setup.disconnect(.openCode, home: home.url)
            XCTAssertEqual(home.json(path) as NSDictionary,
                           ["model": "anthropic/claude-opus-5-5", "permission": ["edit": ["ask"]]] as NSDictionary)
        }
    }

    func testAProviderOfTheSameNameIsPutBack() throws {
        try withHome { home in
            let path = ".config/opencode/opencode.json"
            let own = #"{"provider": {"viberouter": {"options": {"baseURL": "https://router.example.com/v1"}}}}"#
            try home.write(path, own)
            _ = try connect(.openCode, home)
            _ = try connect(.openCode, home)
            try Setup.disconnect(.openCode, home: home.url)
            XCTAssertEqual((home.json(path)["provider"]) as? NSDictionary, (try JSONCDocument(own).value(["provider"])) as? NSDictionary)
        }
    }

    func testABrokenConfigIsLeftAloneAndNamed() throws {
        try withHome { home in
            try home.write(".config/opencode/opencode.json", "{ \"provider\": ")
            var message = ""
            do { _ = try connect(.openCode, home) } catch { message = error.localizedDescription }
            XCTAssertTrue(message.contains(".config/opencode/opencode.json"), message)
            XCTAssertEqual(home.text(".config/opencode/opencode.json"), "{ \"provider\": ")
        }
    }

    // MARK: Gemini CLI and Factory

    func testGeminiUsesItsOwnFolderAndAnAddressWithoutAPath() throws {
        try withHome { home in
            let own = #"{"security": {"auth": {"selectedType": "oauth-personal"}}}"#
            try home.write(".gemini/settings.json", own)
            let message = try connect(.geminiCLI, home)
            XCTAssertTrue(message.contains("gemini-viberouter"), message)
            XCTAssertEqual(home.text(".gemini/settings.json"), own)
            // Gemini CLI appends /v1beta/models/... to this.
            XCTAssertEqual(home.text(".gemini-viberouter/.gemini/.env"),
                           "GOOGLE_GEMINI_BASE_URL=\"http://127.0.0.1:8317\"\nGEMINI_API_KEY=\"\(home.key)\"\n")
            XCTAssertEqual(home.mode(".gemini-viberouter/.gemini/.env"), 0o600)
            let routed = home.json(".gemini-viberouter/.gemini/settings.json")
            XCTAssertEqual((routed["model"] as? [String: String])?["name"], "viberouter/gemini-3-pro")
            try Setup.disconnect(.geminiCLI, home: home.url)
            XCTAssertNil(home.text("bin/gemini-viberouter"))
            XCTAssertNil(home.text(".gemini-viberouter/.gemini/.env"))
        }
    }

    func testFactoryRenamesOldEntriesAndKeepsTheUsers() throws {
        try withHome { home in
            let path = ".factory/config.json"
            try home.write(path, """
            {"custom_models": [
              {"model_display_name": "Mine", "model": "mine"},
              {"model_display_name": "VP: remote", "model": "theirs", "base_url": "https://gateway.example.com"},
              {"model_display_name": "VP: old", "model": "old", "base_url": "http://127.0.0.1:8317", "api_key": "viberouter"}
            ]}
            """)
            XCTAssertTrue(refresh(home))
            var models = try XCTUnwrap(home.json(path)["custom_models"] as? [[String: String]])
            XCTAssertEqual(models.prefix(2).map { $0["model"]! }, ["mine", "theirs"])
            XCTAssertEqual(models.count, 2 + catalog.count)
            XCTAssertEqual(models[2]["model_display_name"], "VibeRouter: [OpenAI (Codex)] gpt-6.1-sol")
            XCTAssertEqual(models[2]["api_key"], home.key)
            try Setup.disconnect(.factory, home: home.url)
            models = try XCTUnwrap(home.json(path)["custom_models"] as? [[String: String]])
            XCTAssertEqual(models.map { $0["model"]! }, ["mine", "theirs"])
        }
    }

    // MARK: Key, port and files

    func testOldSharedKeyIsReplacedButTheUsersOwnKeyIsNot() throws {
        try withHome { home in
            let claude = ".claude/settings.viberouter.json", openCode = ".config/opencode/opencode.json"
            try home.write(claude, #"{"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:8317", "ANTHROPIC_API_KEY": "viberouter", "ANTHROPIC_AUTH_TOKEN": "my-own-key"}}"#)
            try home.write(openCode, #"{"provider": {"viberouter": {"options": {"baseURL": "http://127.0.0.1:8317/v1", "apiKey": "viberouter"}}}}"#)
            XCTAssertTrue(refresh(home))
            let env = home.json(claude)["env"] as? [String: String]
            XCTAssertEqual(env?["ANTHROPIC_API_KEY"], home.key)
            XCTAssertEqual(env?["ANTHROPIC_AUTH_TOKEN"], "my-own-key")
            XCTAssertTrue(try XCTUnwrap(home.text(openCode)).contains(home.key))
            for path in [claude, openCode] { XCTAssertEqual(home.mode(path), 0o600) }
        }
    }

    func testAPortChangeReachesEveryConnectedTool() throws {
        try withHome { home in
            try home.write(t3Path, "{}")
            for kind in CLIHarness.Kind.allCases { _ = try connect(kind, home, codex: anyCodex) }
            XCTAssertTrue(refresh(home, port: 9444))
            for path in [".claude/settings.viberouter.json", ".codex/viberouter.config.toml", ".config/opencode/opencode.json",
                         ".gemini-viberouter/.gemini/.env", ".factory/config.json", t3Path] {
                let text = try XCTUnwrap(home.text(path))
                XCTAssertTrue(text.contains("127.0.0.1:9444"), path)
                XCTAssertFalse(text.contains(":8317"), path)
            }
        }
    }

    func testSymlinkedSettingsStaySymlinks() throws {
        try withHome { home in
            try home.write("dotfiles/opencode.json", "{}\n")
            try FileManager.default.createDirectory(at: home.file(".config/opencode"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: home.file(".config/opencode/opencode.json").path,
                                                       withDestinationPath: "../../dotfiles/opencode.json")
            _ = try connect(.openCode, home)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: home.file(".config/opencode/opencode.json").path),
                           "../../dotfiles/opencode.json")
            XCTAssertTrue(try XCTUnwrap(home.text("dotfiles/opencode.json")).contains("VibeRouter"))
        }
    }

    func testToolsInstalledByHomebrewAndNvmAreFoundWithoutAShellPath() throws {
        try withHome { home in
            for path in [".nvm/versions/node/v9.1.0/bin/gemini", ".nvm/versions/node/v24.2.0/bin/gemini", "brew/bin/codex"] {
                try home.write(path, "#!/bin/sh\n")
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.file(path).path)
            }
            func find(_ name: String) -> String? {
                ToolLocator.executable([name], home: home.url, searchPath: "/usr/bin", systemFolders: [home.file("brew/bin").path])?.path
            }
            XCTAssertEqual(find("gemini"), home.file(".nvm/versions/node/v24.2.0/bin/gemini").path)
            XCTAssertEqual(find("codex"), home.file("brew/bin/codex").path)
            XCTAssertNil(find("opencode"))
        }
    }

    // MARK: Launcher

    func testLaunchersSayWhatIsWrong() throws {
        // What curl reports for /healthz and /v1/models, whether the app is found, and the words expected.
        let cases: [(health: String, models: String, hasApp: Bool, expected: String)] = [
            ("000", "000", false, "cannot find the app"),
            ("000", "000", true, "proxy is not running at http://127.0.0.1:9444"),
            ("503", "503", true, "proxy is not working"),
            ("200", "401", true, "did not accept the access key"),
            ("200", "200", true, "started"),
        ]
        for launcher in ToolLauncher.allCases {
            try withHome { home in
                let command = launcher == .claude ? "claude" : "gemini"
                func stub(_ name: String, _ body: String) throws {
                    try home.write("stubs/" + name, "#!/bin/bash\n" + body + "\n")
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.file("stubs/" + name).path)
                }
                try stub("curl", #"cat > "$HOME/curl-config"; echo "$@" >> "$HOME/curl-arguments"; case "$*" in *healthz) printf "$HEALTH";; *) printf "$MODELS";; esac"#)
                try stub("osascript", "exit 0")
                try stub("sleep", "exit 0")
                try stub("viberouter", "exit 0")
                func launch(_ environment: [String: String]) throws -> (status: Int32, output: String) {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/bash")
                    process.arguments = [home.file("bin/" + launcher.rawValue).path]
                    process.environment = ["HOME": home.url.path, "PATH": home.file("stubs").path + ":/usr/bin:/bin"]
                        .merging(environment) { _, new in new }
                    let output = Pipe()
                    process.standardOutput = output
                    process.standardError = output
                    try process.run()
                    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    process.waitUntilExit()
                    return (process.terminationStatus, text)
                }
                try launcher.install(home: home.url)
                XCTAssertTrue(try launch([:]).output.contains("is not installed"))
                try stub(command, "echo started")
                XCTAssertTrue(try launch([:]).output.contains("press Connect next to"))

                _ = try connect(launcher == .claude ? .claudeCode : .geminiCLI, home, port: 9444)
                for item in cases {
                    var environment = ["HEALTH": item.health, "MODELS": item.models]
                    if item.hasApp { environment["VIBEROUTER_CLI"] = home.file("stubs/viberouter").path }
                    let result = try launch(environment)
                    XCTAssertEqual(result.status, item.expected == "started" ? 0 : 1)
                    XCTAssertTrue(result.output.contains(item.expected), "\(item): \(result.output)")
                }
                // Arguments are visible to every user of the Mac.
                XCTAssertFalse(try XCTUnwrap(home.text("curl-arguments")).contains(home.key))
                XCTAssertTrue(try XCTUnwrap(home.text("curl-config")).contains(home.key))
            }
        }
    }

    // MARK: T3 Code

    private let t3Path = ".t3/userdata/settings.json"

    private func t3Settings(models: String, key: String = "viberouter") -> String {
        """
        {"providerInstances": {
          "router": {"driver": "claudeAgent", "config": {"customModels": \(models)}, "environment": [
            {"name": "ANTHROPIC_BASE_URL", "value": "http://127.0.0.1:8317"}, {"name": "ANTHROPIC_API_KEY", "value": "\(key)"}]},
          "antigravity": {"driver": "antigravity", "displayName": "Mine", "environment": []},
          "codex": {"driver": "codex", "config": {}}}}
        """
    }

    private func instance(_ id: String, _ home: Home) -> [String: Any] {
        ((home.json(t3Path)["providerInstances"] as? [String: Any])?[id] as? [String: Any]) ?? [:]
    }

    func testT3SettingsAreNotTouchedOnANewInstallUntilTurnedOn() throws {
        try withHome { home in
            let own = t3Settings(models: "[]")
            try home.write(t3Path, own)
            XCTAssertTrue(refresh(home))
            T3AntigravityInstances.sync(home: home.url, activeEmail: { "dev@example.com" })
            XCTAssertEqual(home.text(t3Path), own)

            try T3Settings.setEnabled(true, home: home.url)
            XCTAssertTrue(refresh(home, idle: false))
            XCTAssertEqual(home.text(t3Path), own)
            XCTAssertTrue(refresh(home))
            T3AntigravityInstances.sync(home: home.url, activeEmail: { "dev@example.com" })
            XCTAssertEqual(((instance("router", home)["config"] as? [String: Any])?["customModels"] as? [Any])?.count, catalog.count)
            XCTAssertEqual((instance("router", home)["environment"] as? [[String: String]])?.last?["value"], home.key)
            XCTAssertEqual(instance("antigravity", home)["displayName"] as? String, "Antigravity Team · dev@example.com")
            XCTAssertEqual(home.text(t3Path + ".viberouter-bak"), own)

            try T3Settings.setEnabled(false, home: home.url)
            XCTAssertEqual(instance("antigravity", home)["displayName"] as? String, "Mine")
            XCTAssertEqual((instance("antigravity", home)["environment"] as? [Any])?.count, 0)
            XCTAssertEqual(((instance("router", home)["config"] as? [String: Any])?["customModels"] as? [Any])?.count, 0)
            XCTAssertFalse(T3Settings.isEnabled(home: home.url))
        }
    }

    func testT3StaysOnForAnUpgradedInstallAndFollowsAPortChange() throws {
        try withHome { home in
            try home.write(t3Path, t3Settings(models: #"[{"slug": "old", "name": "[Kiro] Old"}, {"slug": "mine", "name": "Mine"}]"#))
            XCTAssertTrue(T3Settings.isEnabled(home: home.url))
            XCTAssertTrue(refresh(home, port: 9444))
            XCTAssertEqual((instance("router", home)["environment"] as? [[String: String]])?.first?["value"], "http://127.0.0.1:9444")
        }
    }

    func testT3SettingsWithTheAccessKeyAreOwnerOnly() throws {
        try withHome { home in
            func open() throws {
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: home.file(t3Path).path)
            }
            try home.write(t3Path, t3Settings(models: "[]"))
            try open()
            try T3Settings.setEnabled(true, home: home.url)
            XCTAssertTrue(refresh(home))
            XCTAssertTrue(home.text(t3Path)?.contains(home.key) == true)
            XCTAssertEqual(home.mode(t3Path), 0o600)
            // Nothing left to change, but the file already holds the key.
            try open()
            let before = home.text(t3Path)
            XCTAssertTrue(refresh(home))
            XCTAssertEqual(home.text(t3Path), before)
            XCTAssertEqual(home.mode(t3Path), 0o600)
        }
    }

    func testT3WriteIsSkippedWhenT3SavedMeanwhile() throws {
        try withHome { home in
            try home.write(t3Path, t3Settings(models: "[]"))
            let newer = t3Settings(models: "[]").replacingOccurrences(of: "Mine", with: "Changed in T3")
            var ledger = ToolLedger(home: home.url)
            let written = try T3Settings.update(home: home.url, ledger: &ledger) { root in
                try? home.write(t3Path, newer)
                return root.merging(["x": 1]) { $1 }
            }
            XCTAssertFalse(written)
            XCTAssertEqual(home.text(t3Path), newer)
        }
    }

    func testT3GetsAProviderOfItsOwnAndLosesItOnDisconnect() throws {
        try withHome { home in
            XCTAssertThrowsError(try connect(.t3Code, home))
            let own = #"{"providerInstances": {"codex": {"driver": "codex", "config": {}}}, "theme": "dark"}"#
            try home.write(t3Path, own)
            XCTAssertFalse(Setup.isConnected(.t3Code, home: home.url))
            _ = try connect(.t3Code, home)
            XCTAssertTrue(Setup.isConnected(.t3Code, home: home.url))
            let provider = instance("viberouter", home), config = provider["config"] as? [String: Any]
            XCTAssertEqual(provider["driver"] as? String, "claudeAgent")
            XCTAssertEqual((config?["customModels"] as? [Any])?.count, catalog.count)
            XCTAssertEqual(config?["homePath"] as? String, home.file(".claude-viberouter").path)
            XCTAssertEqual(home.json(t3Path)["theme"] as? String, "dark")
            XCTAssertEqual(home.mode(t3Path), 0o600)
            func variable(_ name: String) -> String? {
                (instance("viberouter", home)["environment"] as? [[String: Any]])?.first { $0["name"] as? String == name }?["value"] as? String
            }
            XCTAssertEqual(variable("ANTHROPIC_BASE_URL"), "http://127.0.0.1:8317")
            XCTAssertEqual(variable("ANTHROPIC_API_KEY"), home.key)
            XCTAssertEqual(variable("ANTHROPIC_DEFAULT_OPUS_MODEL"), "claude-opus-5-5")

            _ = try connect(.t3Code, home)
            XCTAssertEqual((home.json(t3Path)["providerInstances"] as? [String: Any])?.count, 2)
            let newer = catalog + [["id": "claude-opus-6", "providers": ["claude"]]]
            XCTAssertTrue(Setup.refreshManagedModelPickers(home: home.url, catalog: newer, t3SessionsIdle: { true }))
            XCTAssertEqual(((instance("viberouter", home)["config"] as? [String: Any])?["customModels"] as? [Any])?.count, newer.count)
            XCTAssertEqual(variable("ANTHROPIC_DEFAULT_OPUS_MODEL"), "claude-opus-6")

            try Setup.disconnect(.t3Code, home: home.url)
            XCTAssertFalse(Setup.isConnected(.t3Code, home: home.url))
            XCTAssertEqual(home.json(t3Path) as NSDictionary, try JSONSerialization.jsonObject(with: Data(own.utf8)) as? NSDictionary)
        }
    }

    func testANewKeyReachesT3AfterItMovedTheOldOneToItsSecretStore() throws {
        try withHome { home in
            try home.write(t3Path, "{}")
            _ = try connect(.t3Code, home)
            func key() -> [String: Any]? {
                (instance("viberouter", home)["environment"] as? [[String: Any]])?.first { $0["name"] as? String == "ANTHROPIC_API_KEY" }
            }
            XCTAssertEqual(key()?["sensitive"] as? Bool, true)
            // What T3 Code leaves in the file once it has saved its settings.
            var root = home.json(t3Path), all = try XCTUnwrap(root["providerInstances"] as? [String: Any])
            var provider = instance("viberouter", home)
            provider["environment"] = (provider["environment"] as? [[String: Any]])?.map {
                $0["sensitive"] as? Bool == true ? $0.merging(["value": "", "valueRedacted": true]) { $1 } : $0
            }
            all["viberouter"] = provider
            root["providerInstances"] = all
            try JSONSerialization.data(withJSONObject: root).write(to: home.file(t3Path))
            XCTAssertTrue(refresh(home))
            XCTAssertEqual(key()?["value"] as? String, "")

            try FileManager.default.removeItem(at: home.file(".cli-proxy-api/local-api-key.txt"))
            XCTAssertTrue(refresh(home, idle: false))
            XCTAssertEqual(key()?["value"] as? String, "")
            XCTAssertTrue(refresh(home))
            XCTAssertEqual(key()?["value"] as? String, home.key)
            XCTAssertNil(key()?["valueRedacted"])
        }
    }

    func testAT3ProviderTheUserMadeIsUsedAndOnlyTurnedOff() throws {
        try withHome { home in
            try home.write(t3Path, t3Settings(models: "[]"))
            _ = try connect(.t3Code, home)
            XCTAssertTrue(instance("viberouter", home).isEmpty)
            XCTAssertTrue(Setup.isConnected(.t3Code, home: home.url))
            XCTAssertTrue(refresh(home))

            try Setup.disconnect(.t3Code, home: home.url)
            XCTAssertEqual(instance("router", home)["enabled"] as? Bool, false)
            XCTAssertNil(instance("codex", home)["enabled"])
            XCTAssertFalse(Setup.isConnected(.t3Code, home: home.url))

            _ = try connect(.t3Code, home)
            XCTAssertEqual(instance("router", home)["enabled"] as? Bool, true)
            XCTAssertEqual(((instance("router", home)["config"] as? [String: Any])?["customModels"] as? [Any])?.count, catalog.count)
        }
    }

    func testToolsKeepTheServersModelsWhileItIsOff() throws {
        try withHome { home in
            // Nothing listens on port 1, so reading the list would fail.
            _ = try connect(.openCode, home, port: 1)
            let before = home.text(".config/opencode/opencode.json")
            XCTAssertNotNil(before)
            XCTAssertTrue(Setup.refreshManagedModelPickers(proxyPort: 1, home: home.url, serverIsOff: { true }))
            XCTAssertFalse(Setup.refreshManagedModelPickers(proxyPort: 1, home: home.url, serverIsOff: { false }))
            XCTAssertEqual(home.text(".config/opencode/opencode.json"), before)
        }
    }
}
