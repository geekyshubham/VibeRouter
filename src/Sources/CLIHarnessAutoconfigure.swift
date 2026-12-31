import Foundation

/// A coding tool on this Mac that can send its requests through VibeRouter.
struct CLIHarness: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case claudeCode
        case t3Code
        case codex
        case openCode
        case geminiCLI
        case factory

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .t3Code: return "T3 Code"
            case .codex: return "Codex CLI"
            case .openCode: return "OpenCode"
            case .geminiCLI: return "Gemini CLI"
            case .factory: return "Factory (Droid)"
            }
        }

        var systemImage: String {
            switch self {
            case .claudeCode: return "brain.head.profile"
            case .t3Code: return "macwindow"
            case .codex: return "terminal"
            case .openCode: return "chevron.left.forwardslash.chevron.right"
            case .geminiCLI: return "sparkles"
            case .factory: return "hammer"
            }
        }

        fileprivate var commands: [String] {
            switch self {
            case .claudeCode: return ["claude"]
            case .t3Code: return []
            case .codex: return ["codex"]
            case .openCode: return ["opencode"]
            case .geminiCLI: return ["gemini"]
            case .factory: return ["droid", "factory"]
            }
        }

        /// What Connect will do, in the user's terms.
        var connectNote: String {
            switch self {
            case .claudeCode: return "Adds a claude-viberouter command. The claude command keeps your own sign-in."
            case .t3Code: return "Adds a VibeRouter provider with every model. T3 Code's other providers stay as they are."
            case .codex: return "Adds a Codex profile named viberouter. Codex keeps your own sign-in by default."
            case .openCode: return "Adds VibeRouter's models to OpenCode."
            case .geminiCLI: return "Adds a gemini-viberouter command. The gemini command keeps your own sign-in."
            case .factory: return "Adds VibeRouter's models to Droid."
            }
        }

        /// The step left for the user once the tool is connected.
        func usage(home: URL) -> String {
            switch self {
            case .claudeCode: return "In Terminal, run: \(ToolLauncher.claude.installedPath(home: home) ?? "~/bin/claude-viberouter")"
            case .t3Code: return "In T3 Code, pick a model of the VibeRouter provider. New models appear when T3 Code is not busy."
            case .codex: return "In Terminal, run: codex --profile viberouter"
            case .openCode: return "In OpenCode, pick a model that starts with [VibeRouter]."
            case .geminiCLI: return "In Terminal, run: \(ToolLauncher.gemini.installedPath(home: home) ?? "~/bin/gemini-viberouter")"
            case .factory: return "In Droid, pick a model that starts with VibeRouter."
            }
        }
    }

    let kind: Kind
    let isInstalled: Bool
    let isConnected: Bool
    /// One line under the tool's name.
    let detail: String

    var id: String { kind.rawValue }
}

/// Connects coding tools to VibeRouter and disconnects them again. Everything written is either in a
/// file of our own or under our own name inside the tool's file, so it can be taken out exactly.
enum CLIHarnessAutoconfigure {
    typealias Kind = CLIHarness.Kind

    private static let backupSuffix = ".viberouter-bak"
    static let defaultPort = 8317
    private static var userHome: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// The port tools connect to. The `viberouter` command reads the app's setting too.
    static var clientPort: Int {
        let stored = CFPreferencesCopyAppValue("clientPort" as CFString, ToolLauncher.appBundleID as CFString) as? Int
        return stored.flatMap { (1...65_535).contains($0) ? $0 : nil } ?? defaultPort
    }

    /// This install's key. A temporary home, as in tests, gets a key of its own.
    static func apiKey(home: URL) -> String {
        home.standardizedFileURL == userHome.standardizedFileURL
            ? LocalAPIKey.current
            : SecretFile.loadOrCreate(at: home.appendingPathComponent(".cli-proxy-api/local-api-key.txt"), prefix: "vr-")
    }

    /// Keys VibeRouter wrote before. Any other key in a tool's settings is the user's choice.
    static func isOwnKey(_ value: String) -> Bool { value == LocalAPIKey.legacyShared || value.hasPrefix("vr-") }

    // MARK: - Files

    private enum Files {
        static func claudeSettings(_ home: URL) -> URL { home.appendingPathComponent(".claude/settings.viberouter.json") }
        static func codexConfig(_ home: URL) -> URL { home.appendingPathComponent(".codex/config.toml") }
        static func codexProfile(_ home: URL) -> URL { home.appendingPathComponent(".codex/viberouter.config.toml") }
        static func codexCatalog(_ home: URL) -> URL { home.appendingPathComponent(".codex/viberouter-models.json") }
        static func openCode(_ home: URL) -> [URL] {
            ["opencode.json", "opencode.jsonc"].map { home.appendingPathComponent(".config/opencode/" + $0) }
        }
        static func gemini(_ home: URL) -> URL { home.appendingPathComponent(".gemini/settings.json") }
        static func routedGemini(_ home: URL) -> URL { home.appendingPathComponent(".gemini-viberouter/.gemini/settings.json") }
        static func routedGeminiEnv(_ home: URL) -> URL { home.appendingPathComponent(".gemini-viberouter/.gemini/.env") }
        static func factory(_ home: URL) -> URL { home.appendingPathComponent(".factory/config.json") }
        static func t3(_ home: URL) -> URL { home.appendingPathComponent(".t3/userdata/settings.json") }
    }

    // MARK: - Discovery

    static func discover(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [CLIHarness] {
        Kind.allCases.map { kind in
            let connected = isConnected(kind, home: home)
            return CLIHarness(
                kind: kind,
                isInstalled: ToolLocator.executable(kind.commands, home: home) != nil || configExists(kind, home: home),
                isConnected: connected,
                detail: connected ? kind.usage(home: home) : kind.connectNote
            )
        }
    }

    private static func configExists(_ kind: Kind, home: URL) -> Bool {
        switch kind {
        case .claudeCode: return ToolFile.exists(home.appendingPathComponent(".claude/settings.json"))
        case .t3Code: return T3Settings.isInstalled(home: home)
        case .codex: return ToolFile.exists(Files.codexConfig(home))
        case .openCode: return Files.openCode(home).contains(where: ToolFile.exists)
        case .geminiCLI: return ToolFile.exists(Files.gemini(home))
        case .factory: return ToolFile.exists(Files.factory(home))
        }
    }

    static func isConnected(_ kind: Kind, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        switch kind {
        case .claudeCode:
            return isLoopback(readDocument(Files.claudeSettings(home))?.value(["env", "ANTHROPIC_BASE_URL"]))
        case .t3Code:
            return T3Settings.isConnected(home: home)
        case .codex:
            return ToolFile.exists(Files.codexProfile(home)) || codexConfig(home).map(hasOldCodexSetup) == true
        case .openCode:
            return Files.openCode(home).contains { isLoopback(readDocument($0)?.value(openCodeBaseURL)) }
        case .geminiCLI:
            return ToolFile.exists(Files.routedGeminiEnv(home)) || isLoopback(readDocument(Files.gemini(home))?.value(["env", "GEMINI_API_BASE"]))
        case .factory:
            return (readDocument(Files.factory(home))?.value(["custom_models"]) as? [[String: Any]])?.contains(where: isOwnFactoryModel) == true
        }
    }

    private static func readDocument(_ url: URL) -> JSONCDocument? { ToolFile.text(url).flatMap { try? JSONCDocument($0) } }

    /// Throws instead of starting over when the file is there but cannot be read, so a damaged
    /// settings file is never replaced by a stub.
    private static func documentForEditing(_ url: URL) throws -> JSONCDocument {
        guard ToolFile.exists(url) else { return try JSONCDocument("") }
        guard let document = readDocument(url) else { throw AutoconfigureError.unparseableConfig(url.path) }
        return document
    }

    private static func save(_ document: JSONCDocument, to url: URL, mode: Int? = 0o600) throws {
        guard ToolFile.text(url) != document.text else { return }
        try ToolFile.write(document.text, to: url, mode: mode)
    }

    private static func isLoopback(_ value: Any?) -> Bool {
        guard let host = (value as? String).flatMap({ URL(string: $0)?.host }) else { return false }
        return LocalRequestGuard.isLoopback(hostPort: host)
    }

    /// Only our own name on this Mac is not enough to call a setting ours in a shared place such as
    /// the main Claude settings: another local gateway may be on another port.
    private static func isLocalProxyURL(_ value: String, ports: Set<Int>) -> Bool {
        isLoopback(value) && URL(string: value)?.port.map(ports.contains) == true
    }

    // MARK: - Connect

    /// Returns what happened and what is left for the user to do.
    @discardableResult
    static func autoconfigure(_ kind: Kind, proxyPort: Int = clientPort,
                              home: URL = FileManager.default.homeDirectoryForCurrentUser,
                              catalog supplied: [[String: Any]]? = nil,
                              codex: URL? = nil) throws -> String {
        syncLock.lock()
        defer { syncLock.unlock() }
        let key = apiKey(home: home)
        let catalog = (supplied ?? requestProxyModels(port: proxyPort, key: key) ?? [])
            .filter { ModelProviderLabel.pickerOption(for: $0) != nil }
        guard !catalog.isEmpty else { throw AutoconfigureError.noModels }
        let base = "http://127.0.0.1:\(proxyPort)"
        var ledger = ToolLedger(home: home)
        var note = ""
        switch kind {
        case .claudeCode:
            try connectClaudeCode(home: home, baseURL: base, key: key, catalog: catalog, ports: ports(ledger, proxyPort))
        case .t3Code:
            try T3Settings.connect(home: home, baseURL: base, key: key, catalog: catalog, ports: ports(ledger, proxyPort), ledger: &ledger)
            if ToolLocator.executable(Kind.claudeCode.commands, home: home) == nil { note = " It runs these models with Claude Code, so install that too." }
        case .codex:
            let restoredDefault = try connectCodex(home: home, baseURL: base + "/v1", key: key, catalog: catalog,
                                                   codex: codex ?? ToolLocator.executable(Kind.codex.commands, home: home))
            if restoredDefault { note = " Plain codex uses your own sign-in again." }
        case .openCode:
            try connectOpenCode(home: home, baseURL: base + "/v1", key: key, catalog: catalog, ledger: &ledger)
        case .geminiCLI:
            try connectGemini(home: home, baseURL: base, key: key, catalog: catalog)
        case .factory:
            try connectFactory(home: home, baseURL: base, key: key, catalog: catalog)
        }
        if ledger.port == nil { ledger.set("port", proxyPort) }
        try ledger.save()
        return "\(kind.displayName) is connected. \(kind.usage(home: home))\(note)"
    }

    static func autoconfigureAll() -> (ok: [String], failed: [String]) {
        var ok: [String] = []
        var failed: [String] = []
        for tool in discover() where tool.isInstalled && !tool.isConnected {
            do {
                ok.append(try autoconfigure(tool.kind))
            } catch {
                failed.append("\(tool.kind.displayName): \(error.localizedDescription)")
            }
        }
        return (ok, failed)
    }

    /// Ports our entries may still name: the current one, and the one they were last written for.
    private static func ports(_ ledger: ToolLedger, _ current: Int) -> Set<Int> { [current, ledger.port ?? defaultPort] }

    private static func connectClaudeCode(home: URL, baseURL: String, key: String, catalog: [[String: Any]], ports: Set<Int>) throws {
        // Clean up settings left by older installs and by Claude Code's /model
        // command. Proxy sessions get their own config directory below so later
        // model changes cannot be persisted into the native subscription.
        try stripProxySettingsFromMainClaudeSettings(in: home.appendingPathComponent(".claude"), ports: ports)
        let url = Files.claudeSettings(home)
        var document = try documentForEditing(url)
        for (name, value) in [
            "ANTHROPIC_BASE_URL": baseURL,
            "ANTHROPIC_API_KEY": key,
            "ANTHROPIC_AUTH_TOKEN": key,
            "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY": "1",
            // Identify maintenance requests so Codex can use low effort for
            // compaction while keeping the user's coding effort intact.
            "CLAUDE_CODE_GATEWAY_HINT_HEADERS": "1",
            "API_TIMEOUT_MS": "1800000",
            // Let Claude Code choose the selected model's compaction window.
            // A global percentage tuned for Kiro causes premature compaction
            // and repeated refills when switching to GPT or other providers.
        ] { try document.set(value, at: ["env", name]) }
        try updateClaude(&document, catalog: catalog, home: home)
        try save(document, to: url)
        try ToolLauncher.claude.install(home: home)
    }

    private static func updateClaude(_ document: inout JSONCDocument, catalog: [[String: Any]], home: URL) throws {
        guard let root = document.root,
              let updated = refreshedClaudePicker(root: root, catalog: catalog, nativeModels: nativeCodexModels(home: home)) else { return }
        for key in ["model", "modelPicker"] {
            if let value = updated[key] { try document.set(value, at: [key]) }
        }
        let env = updated["env"] as? [String: Any] ?? [:]
        for name in (root["env"] as? [String: Any] ?? [:]).keys where env[name] == nil { try document.remove(["env", name]) }
        for (name, value) in env { try document.set(value, at: ["env", name]) }
    }

    /// Used when the user has not picked a model for `claude-viberouter`, or their pick is gone.
    static let preferredClaudeModels = ["kiro/claude-opus-5.5"]
    static let fallbackClaudeModels = ["gpt-6.1-sol", "gpt-6-sol", "gpt-5.5"]

    static func defaultClaudeModel(available ids: [String]) -> String? {
        preferredClaudeModels.first(where: ids.contains)
    }

    /// Picker rows in catalog order, with the launch default listed first.
    static func claudePickerOptions(catalog: [[String: Any]], defaultModel: String?,
                                    nativeModels: [String: [String: Any]] = [:]) -> [[String: Any]] {
        let options = catalog.compactMap { entry -> [String: Any]? in
            guard var option = ModelProviderLabel.pickerOption(for: entry) else { return nil }
            if let known = claudeBehavesAs(for: entry, nativeModels: nativeModels) { option["behavesAs"] = known }
            return option
        }
        guard let defaultModel,
              let index = options.firstIndex(where: { $0["model"] as? String == defaultModel })
        else { return options }
        var ordered = options
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    /// Claude Code offers a reasoning level only for model IDs it recognizes. A row whose route
    /// forwards effort borrows a known Claude model's capabilities; the ID it sends is unchanged.
    static func claudeBehavesAs(for entry: [String: Any], nativeModels: [String: [String: Any]]) -> String? {
        guard let id = entry["id"] as? String, !id.hasPrefix("claude-") else { return nil }
        if id.hasPrefix(KiroDirectProvider.modelPrefix) {
            let upstream = String(id.dropFirst(KiroDirectProvider.modelPrefix.count))
            guard upstream.hasPrefix("claude-"), KiroDirectProvider.acceptsEffort(upstream) else { return nil }
            return upstream.replacingOccurrences(of: ".", with: "-")
        }
        return reasoningLevels(for: entry, nativeModels: nativeModels).isEmpty ? nil : "claude-opus-5-5"
    }

    static func refreshedClaudePicker(root: [String: Any], catalog: [[String: Any]],
                                      nativeModels: [String: [String: Any]] = [:]) -> [String: Any]? {
        let ids = catalog.compactMap { ModelProviderLabel.pickerOption(for: $0)?["model"] as? String }
        var updated = root
        if (root["model"] as? String).map(ids.contains) != true,
           let model = defaultClaudeModel(available: ids) ?? fallbackClaudeModels.first(where: ids.contains) ?? ids.first {
            updated["model"] = model
        }
        let options = claudePickerOptions(catalog: catalog, defaultModel: updated["model"] as? String, nativeModels: nativeModels)
        var picker = root["modelPicker"] as? [String: Any] ?? ["replaceBuiltInOptions": true]
        picker["options"] = options
        updated["modelPicker"] = picker
        var env = root["env"] as? [String: Any] ?? [:]
        for family in ["OPUS", "SONNET", "HAIKU"] {
            for suffix in ["", "_NAME", "_DESCRIPTION"] {
                env.removeValue(forKey: "ANTHROPIC_DEFAULT_\(family)_MODEL" + suffix)
            }
        }
        env.merge(claudeModelAliases(catalog: catalog)) { _, live in live }
        updated["env"] = env
        return updated
    }

    /// Points Claude Code's Opus, Sonnet and Haiku shortcuts at the newest version on offer.
    static func claudeModelAliases(catalog: [[String: Any]]) -> [String: String] {
        let usable = catalog.filter { ModelProviderLabel.pickerOption(for: $0) != nil }
        var aliases: [String: String] = [:]
        for family in ["opus", "sonnet", "haiku"] {
            let ranked = usable.compactMap { entry in
                (entry["id"] as? String).flatMap { claudeVersion(of: $0, family: family) }.map { (entry: entry, version: $0) }
            }
            guard let newest = ranked.max(by: { $0.version < $1.version })?.entry else { continue }
            let tagged = ModelProviderLabel.tag(newest)
            let prefix = "ANTHROPIC_DEFAULT_\(family.uppercased())_MODEL"
            aliases[prefix] = newest["id"] as? String
            aliases[prefix + "_NAME"] = tagged["display_name"] as? String
            aliases[prefix + "_DESCRIPTION"] = tagged["description"] as? String
        }
        return aliases
    }

    /// The version in names such as `claude-opus-5-6`, `kiro/claude-opus-5.5` and
    /// `claude-haiku-4-5-20251001`. Of two equal versions, Claude's own route ranks above Kiro's.
    private static func claudeVersion(of id: String, family: String) -> (Int, Int, Int)? {
        let pattern = "^(kiro/)?claude-\(family)-([0-9]{1,2})(?:[-.]([0-9]{1,2}))?(?:-[0-9]{8})?$"
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) else { return nil }
        func group(_ index: Int) -> String? { Range(match.range(at: index), in: id).map { String(id[$0]) } }
        return (group(2).flatMap(Int.init) ?? 0, group(3).flatMap(Int.init) ?? 0, group(1) == nil ? 1 : 0)
    }

    // MARK: - Codex

    /// Codex reads `~/.codex/viberouter.config.toml` only for `--profile viberouter`, so the user's
    /// own provider stays the default. Returns whether an older setup had taken over that default.
    private static func connectCodex(home: URL, baseURL: String, key: String, catalog: [[String: Any]], codex: URL?) throws -> Bool {
        let restoredDefault = try removeOldCodexSetup(home: home)
        let profile = Files.codexProfile(home), models = Files.codexCatalog(home)
        let before = (ToolFile.text(profile), ToolFile.text(models))
        try writeCodexProfile(home: home, baseURL: baseURL, key: key, catalog: catalog)
        if let codex, !codexAccepts(profileIn: profile.deletingLastPathComponent(), codex: codex) {
            for (url, text) in [(profile, before.0), (models, before.1)] {
                if let text { try ToolFile.write(text, to: url) } else { try ToolFile.remove(url) }
            }
            throw AutoconfigureError.codexRejected
        }
        return restoredDefault
    }

    private static func writeCodexProfile(home: URL, baseURL: String, key: String, catalog: [[String: Any]]) throws {
        let ids = catalog.compactMap { $0["id"] as? String }
        let entries = codexModelEntries(catalog: catalog, nativeModels: nativeCodexModels(home: home))
        var models = try JSONCDocument("")
        try models.set(entries, at: ["models"])
        try save(models, to: Files.codexCatalog(home))

        let url = Files.codexProfile(home)
        let current = ToolFile.text(url)
        var profile = TOMLDocument(current ?? "# Used by `codex --profile viberouter`. Written by VibeRouter.\nmodel_provider = \"\(providerKey)\"\n")
        let provider = ["model_providers", providerKey]
        if profile.string("model").map(ids.contains) != true,
           let model = (fallbackClaudeModels + openAIModelPreferences).first(where: ids.contains) ?? ids.first {
            profile.set("model", to: model)
        }
        profile.set("model_provider", to: providerKey)
        profile.set("model_catalog_json", to: Files.codexCatalog(home).path)
        for (name, value) in [("name", "VibeRouter"), ("base_url", baseURL), ("wire_api", "responses")] {
            profile.set(name, to: value, in: provider)
        }
        // Kept here because `env_key` needs a variable that the user would have to export by hand.
        if profile.string("experimental_bearer_token", in: provider).map(isOwnKey) != false {
            profile.set("experimental_bearer_token", to: key, in: provider)
        }
        if profile.text != current { try ToolFile.write(profile.text, to: url) }
    }

    /// Loads the profile with the installed Codex, which refuses settings it does not know. Offline.
    static func codexAccepts(profileIn codexHome: URL, codex: URL) -> Bool {
        let process = Process()
        process.executableURL = codex
        process.arguments = ["--profile", providerKey, "mcp", "list"]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHome.path
        // An npm install starts with `env node`, and node sits beside it.
        environment["PATH"] = codex.deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do { try process.run() } catch {
            NSLog("[ToolSetup] Could not run Codex to check its settings: %@", error.localizedDescription)
            return true
        }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        timeout.cancel()
        // Too slow is not the same as refused.
        if process.terminationReason == .uncaughtSignal || process.terminationStatus == 0 { return true }
        NSLog("[ToolSetup] Codex refused its settings: %@", output)
        return false
    }

    private static func codexConfig(_ home: URL) -> TOMLDocument? { ToolFile.text(Files.codexConfig(home)).map(TOMLDocument.init) }

    private static func hasOldCodexSetup(_ config: TOMLDocument) -> Bool {
        [providerKey, legacyProviderKey].contains { isLoopback(config.string("base_url", in: ["model_providers", $0])) }
    }

    /// Setups by older versions put our provider in config.toml with a protocol Codex no longer
    /// loads, so no codex command could start.
    private static func isBrokenCodexSetup(_ config: TOMLDocument) -> Bool {
        [providerKey, legacyProviderKey].contains {
            let table = ["model_providers", $0]
            return isLoopback(config.string("base_url", in: table)) && config.string("wire_api", in: table) == "chat"
        }
    }

    @discardableResult
    private static func removeOldCodexSetup(home: URL) throws -> Bool {
        let url = Files.codexConfig(home)
        guard let text = ToolFile.text(url), case let config = TOMLDocument(text), hasOldCodexSetup(config) else { return false }
        let backup = TOMLDocument(ToolFile.text(URL(fileURLWithPath: url.path + backupSuffix)) ?? "")
        var updated = config
        var ownedDefault = false
        for name in [providerKey, legacyProviderKey] {
            let table = ["model_providers", name]
            guard isLoopback(config.string("base_url", in: table)) else { continue }
            updated.removeTable(table)
            updated.removeTable(["profiles", name])
            // Older versions appended the key at the end of the file, where it landed in the
            // last table, and replaced every other provider choice in the file.
            for choice in config.strings(forKey: "model_provider") where choice.value == name && choice.table != ["profiles", name] {
                if choice.table.isEmpty { ownedDefault = true }
                if let previous = backup.string("model_provider", in: choice.table), previous != name {
                    updated.set("model_provider", to: previous, in: choice.table)
                } else {
                    updated.removeKey("model_provider", in: choice.table)
                }
            }
        }
        updated.removeComment("# --- VibeRouter (auto-configured) ---")
        updated.removeComment("# --- VibeProxy (auto-configured) ---")
        try ToolFile.write(updated.text, to: url, mode: nil)
        for name in [providerKey, legacyProviderKey] {
            try ToolFile.remove(url.deletingLastPathComponent().appendingPathComponent(name + ".env"))
        }
        return ownedDefault
    }

    // MARK: - OpenCode

    private static let openCodeBaseURL = ["provider", providerKey, "options", "baseURL"]

    private static func connectOpenCode(home: URL, baseURL: String, key: String, catalog: [[String: Any]], ledger: inout ToolLedger) throws {
        let files = Files.openCode(home)
        // OpenCode reads both files. Stay in the one that already has our provider.
        let url = files.first { readDocument($0)?.value(["provider", providerKey]) != nil } ?? files.first(where: ToolFile.exists) ?? files[0]
        var document = try documentForEditing(url)
        if isLoopback(document.value(["provider", legacyProviderKey, "options", "baseURL"])) {
            try document.remove(["provider", legacyProviderKey])
            if let pinned = document.value(["model"]) as? String, pinned.hasPrefix(legacyProviderKey + "/") {
                try document.set(providerKey + pinned.dropFirst(legacyProviderKey.count), at: ["model"])
            }
        }
        let existing = document.value(["provider", providerKey])
        if existing == nil || !isLoopback(document.value(openCodeBaseURL)) {
            ledger.remember(Kind.openCode.rawValue, "provider", existing)
        }
        try document.set([
            "npm": "@ai-sdk/openai-compatible",
            "name": "VibeRouter",
            "options": ["baseURL": baseURL, "apiKey": key],
            "models": openCodeModelEntries(catalog: catalog),
        ] as [String: Any], at: ["provider", providerKey])

        // OpenCode treats enabled_providers as a whitelist when it is present,
        // so a provider missing from it is written but never offered.
        if var enabled = document.value(["enabled_providers"]) as? [String] {
            enabled.removeAll { $0 == legacyProviderKey }
            if !enabled.contains(providerKey) { enabled.append(providerKey) }
            try document.set(enabled, at: ["enabled_providers"])
        }
        if !files.contains(where: { readDocument($0)?.value(["model"]) != nil }) {
            let ids = catalog.compactMap { $0["id"] as? String }
            if let model = anthropicModelPreferences.first(where: ids.contains) ?? ids.sorted().first {
                try document.set("\(providerKey)/\(openCodeModelKey(model))", at: ["model"])
            }
        }
        try save(document, to: url)
    }

    // MARK: - Gemini CLI

    /// Gemini CLI takes its address and key from environment variables, never from settings.json,
    /// and only in API-key mode. A folder of its own gives it both without changing the user's
    /// Google sign-in. It adds `/v1beta/models/...` itself, so the address has no path.
    private static func connectGemini(home: URL, baseURL: String, key: String, catalog: [[String: Any]]) throws {
        try removeOldGeminiSetup(home: home)
        let url = Files.routedGemini(home)
        var document = try documentForEditing(url)
        try document.set("gemini-api-key", at: ["security", "auth", "selectedType"])
        try updateGemini(&document, catalog: catalog)
        try save(document, to: url)
        try writeGeminiEnv(home: home, baseURL: baseURL, key: key)
        try ToolLauncher.gemini.install(home: home)
    }

    private static func writeGeminiEnv(home: URL, baseURL: String, key: String) throws {
        let text = "GOOGLE_GEMINI_BASE_URL=\"\(baseURL)\"\nGEMINI_API_KEY=\"\(key)\"\n"
        let url = Files.routedGeminiEnv(home)
        if ToolFile.text(url) != text { try ToolFile.write(text, to: url) }
    }

    private static func updateGemini(_ document: inout JSONCDocument, catalog: [[String: Any]]) throws {
        let updated = refreshedGeminiModels(root: document.root ?? [:], catalog: catalog)
        if let aliases = (updated["modelConfigs"] as? [String: Any])?["customAliases"] {
            try document.set(aliases, at: ["modelConfigs", "customAliases"])
        }
        let ids = catalog.compactMap { entry in ModelProviderLabel.pickerOption(for: entry)?["model"] as? String }
        let chosen = document.value(["model", "name"]) as? String
        let isGone = chosen.map { $0.hasPrefix(geminiAliasPrefix) && !ids.contains(String($0.dropFirst(geminiAliasPrefix.count))) } ?? true
        let native = ids.filter { $0.hasPrefix("gemini-") }
        if isGone, let model = native.first(where: { $0.contains("pro") }) ?? native.first ?? ids.first {
            try document.set(geminiAliasPrefix + model, at: ["model", "name"])
        }
    }

    /// Older versions wrote settings that Gemini CLI does not read.
    private static func removeOldGeminiSetup(home: URL) throws {
        let url = Files.gemini(home)
        guard ToolFile.exists(url) else { return }
        var document = try documentForEditing(url)
        for name in ["GEMINI_API_BASE", "GOOGLE_GEMINI_BASE_URL"] where isLoopback(document.value(["env", name])) {
            try document.remove(["env", name])
        }
        if (document.value(["env", "GEMINI_API_KEY"]) as? String).map(isOwnKey) == true { try document.remove(["env", "GEMINI_API_KEY"]) }
        for alias in (document.value(["modelConfigs", "customAliases"]) as? [String: Any] ?? [:]).keys where alias.hasPrefix(geminiAliasPrefix) {
            try document.remove(["modelConfigs", "customAliases", alias])
        }
        for path in [["env"], ["modelConfigs", "customAliases"], ["modelConfigs"]] where (document.value(path) as? [String: Any])?.isEmpty == true {
            try document.remove(path)
        }
        try save(document, to: url, mode: nil)
    }

    // MARK: - Factory

    private static func connectFactory(home: URL, baseURL: String, key: String, catalog: [[String: Any]]) throws {
        let url = Files.factory(home)
        var document = try documentForEditing(url)
        let kept = (document.value(["custom_models"]) as? [[String: Any]] ?? []).filter { !isOwnFactoryModel($0) }
        try document.set(kept + factoryModelEntries(catalog: catalog, baseURL: baseURL, apiKey: key), at: ["custom_models"])
        try save(document, to: url)
    }

    static let factoryPrefix = "VibeRouter: "

    /// "VP:" is what older versions wrote.
    private static func isOwnFactoryModel(_ entry: [String: Any]) -> Bool {
        let name = entry["model_display_name"] as? String ?? ""
        return (name.hasPrefix("VibeRouter:") || name.hasPrefix("VP:")) && isLoopback(entry["base_url"])
    }

    // MARK: - Disconnect

    /// Takes out what Connect added and puts back what it replaced. Everything else in the tool's
    /// files stays, including changes made since.
    @discardableResult
    static func disconnect(_ kind: Kind, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> String {
        syncLock.lock()
        defer { syncLock.unlock() }
        var ledger = ToolLedger(home: home)
        switch kind {
        case .claudeCode:
            try ToolLauncher.claude.remove(home: home)
            try stripProxySettingsFromMainClaudeSettings(in: home.appendingPathComponent(".claude"), ports: ports(ledger, clientPort))
            try removeClaudeSettings(home: home)
        case .t3Code:
            try T3Settings.disconnect(home: home)
            return "T3 Code is disconnected and uses its other providers."
        case .codex:
            try removeOldCodexSetup(home: home)
            try ToolFile.remove(Files.codexProfile(home))
            try ToolFile.remove(Files.codexCatalog(home))
        case .openCode:
            for url in Files.openCode(home) where ToolFile.exists(url) { try disconnectOpenCode(url, ledger: ledger) }
        case .geminiCLI:
            try ToolLauncher.gemini.remove(home: home)
            try removeOldGeminiSetup(home: home)
            try ToolFile.remove(Files.routedGeminiEnv(home))
        case .factory:
            let url = Files.factory(home)
            guard ToolFile.exists(url) else { break }
            var document = try documentForEditing(url)
            guard let models = document.value(["custom_models"]) as? [[String: Any]] else { break }
            let kept = models.filter { !isOwnFactoryModel($0) }
            if kept.isEmpty { try document.remove(["custom_models"]) } else { try document.set(kept, at: ["custom_models"]) }
            try save(document, to: url, mode: nil)
        }
        ledger.set(kind.rawValue, nil)
        try ledger.save()
        return "\(kind.displayName) is disconnected and uses its own settings again."
    }

    /// The file is ours, but the user may have added permissions or hooks to it.
    private static func removeClaudeSettings(home: URL) throws {
        let url = Files.claudeSettings(home)
        guard ToolFile.exists(url) else { return }
        var document = try documentForEditing(url)
        try document.remove(["model"])
        try document.remove(["modelPicker"])
        for name in (document.value(["env"]) as? [String: Any] ?? [:]).keys where claudeProxyKeys.contains(name) {
            try document.remove(["env", name])
        }
        if (document.value(["env"]) as? [String: Any])?.isEmpty == true { try document.remove(["env"]) }
        if document.root?.isEmpty == true { try ToolFile.remove(url) } else { try save(document, to: url) }
    }

    private static func disconnectOpenCode(_ url: URL, ledger: ToolLedger) throws {
        var document = try documentForEditing(url)
        guard isLoopback(document.value(openCodeBaseURL)) else { return }
        if case .value(let previous) = ledger.previous(Kind.openCode.rawValue, "provider") {
            try document.set(previous, at: ["provider", providerKey])
        } else {
            try document.remove(["provider", providerKey])
            if (document.value(["provider"]) as? [String: Any])?.isEmpty == true { try document.remove(["provider"]) }
            // A model or whitelist entry from a provider that is gone would stop OpenCode.
            for name in ["model", "small_model"] where (document.value([name]) as? String)?.hasPrefix(providerKey + "/") == true {
                try document.remove([name])
            }
            if let enabled = document.value(["enabled_providers"]) as? [String], enabled.contains(providerKey) {
                try document.set(enabled.filter { $0 != providerKey }, at: ["enabled_providers"])
            }
        }
        try save(document, to: url, mode: nil)
    }

    // MARK: - Refresh

    static let syncLock = NSRecursiveLock()
    /// How long the proxy must carry no model traffic before T3's settings are rewritten.
    static let t3QuietSeconds: TimeInterval = 120

    /// Brings every connected tool up to date: models, access key, port and files from older
    /// versions. Tools that are not connected are not touched. A single fetch is shared by all
    /// writers; when the model list is unavailable, the last good lists stay.
    @discardableResult
    static func refreshManagedModelPickers(proxyPort: Int = clientPort,
                                          home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                          catalog supplied: [[String: Any]]? = nil,
                                          includeT3: Bool = true,
                                          serverIsOff: () -> Bool = { RemoteServer.shared.isConfigured && RemoteServer.shared.route == nil },
                                          t3SessionsIdle: () -> Bool = { ProxyActivity.isQuiet(for: t3QuietSeconds) }) -> Bool {
        guard syncLock.try() else { return true }
        defer { syncLock.unlock() }
        let connected = Kind.allCases.filter { $0 != .t3Code && isConnected($0, home: home) }
        let followsT3 = T3Settings.isEnabled(home: home)
        let updatesT3 = includeT3 && followsT3
        if connected.isEmpty && !updatesT3 && supplied == nil { return true }
        var ledger = ToolLedger(home: home)
        // The server's models are the ones that count. While it is off, the tools keep its last list.
        func mayRead() -> Bool { !serverIsOff() || (ledger.port ?? proxyPort) != proxyPort }
        guard supplied != nil || mayRead() else { return true }
        guard let catalog = supplied ?? requestProxyModels(port: proxyPort, key: apiKey(home: home)) else { return false }
        // It may have gone while its list was read, and then this Mac answered.
        guard supplied != nil || mayRead() else { return true }
        let base = "http://127.0.0.1:\(proxyPort)"
        var succeeded = true
        for kind in connected {
            do {
                try refresh(kind, home: home, baseURL: base, catalog: catalog)
            } catch {
                // One unreadable file must not keep the other tools on an old key.
                NSLog("[ToolSetup] Could not update %@: %@", kind.displayName, error.localizedDescription)
                succeeded = false
            }
        }
        do {
            // T3 closes a provider's running sessions when its settings change. Wait until no
            // T3 session has used the proxy for a while; the next refresh retries.
            let writesT3 = updatesT3 && t3SessionsIdle()
            if writesT3 {
                let models = nativeCodexModels(home: home), ports = ports(ledger, proxyPort)
                let key = apiKey(home: home), oldKey = T3Settings.providerWithOldKey(ledger, key: key)
                let written = try T3Settings.update(home: home, ledger: &ledger) { root in
                    refreshedT3Settings(root: root, catalog: catalog, proxyPort: proxyPort, nativeModels: models,
                                        ports: ports, apiKey: key, withOldKey: oldKey)
                }
                if written { T3Settings.rememberKey(key, in: &ledger) }
            }
            if !connected.isEmpty || updatesT3 {
                // Move on to the new port only once everything that named the old one has.
                if succeeded, writesT3 || !followsT3 { ledger.set("port", proxyPort) }
                try ledger.save()
            }
        } catch {
            NSLog("[ToolSetup] Could not update T3 Code: %@", error.localizedDescription)
            succeeded = false
        }
        return succeeded
    }

    private static func refresh(_ kind: Kind, home: URL, baseURL: String, catalog: [[String: Any]]) throws {
        let key = apiKey(home: home)
        switch kind {
        case .claudeCode:
            let url = Files.claudeSettings(home)
            var document = try documentForEditing(url)
            try document.set(baseURL, at: ["env", "ANTHROPIC_BASE_URL"])
            for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"] { try renewKey(&document, at: ["env", name], key: key) }
            try updateClaude(&document, catalog: catalog, home: home)
            try save(document, to: url)
            try ToolLauncher.claude.refresh(home: home)
        case .t3Code:
            break // Waits until T3 Code is idle, so the caller does it.
        case .codex:
            if let config = codexConfig(home), isBrokenCodexSetup(config) {
                try removeOldCodexSetup(home: home)
                try writeCodexProfile(home: home, baseURL: baseURL + "/v1", key: key, catalog: catalog)
            } else if ToolFile.exists(Files.codexProfile(home)) {
                try writeCodexProfile(home: home, baseURL: baseURL + "/v1", key: key, catalog: catalog)
            } else {
                // The user repaired the old setup by hand. Leave it, but keep the key file we wrote current.
                let env = home.appendingPathComponent(".codex/\(providerKey).env")
                let text = "export VIBEROUTER_API_KEY=\"\(key)\"\n"
                if ToolFile.exists(env), ToolFile.text(env) != text { try ToolFile.write(text, to: env) }
            }
        case .openCode:
            for url in Files.openCode(home) {
                guard var document = readDocument(url), isLoopback(document.value(openCodeBaseURL)) else { continue }
                try document.set(baseURL + "/v1", at: openCodeBaseURL)
                try renewKey(&document, at: ["provider", providerKey, "options", "apiKey"], key: key)
                try document.set(openCodeModelEntries(catalog: catalog), at: ["provider", providerKey, "models"])
                try save(document, to: url)
            }
        case .geminiCLI:
            guard ToolFile.exists(Files.routedGeminiEnv(home)) else {
                if !catalog.isEmpty { try connectGemini(home: home, baseURL: baseURL, key: key, catalog: catalog) }
                return
            }
            var document = try documentForEditing(Files.routedGemini(home))
            try updateGemini(&document, catalog: catalog)
            try save(document, to: Files.routedGemini(home))
            try writeGeminiEnv(home: home, baseURL: baseURL, key: key)
            try ToolLauncher.gemini.refresh(home: home)
        case .factory:
            let url = Files.factory(home)
            var document = try documentForEditing(url)
            guard let models = document.value(["custom_models"]) as? [[String: Any]], let own = models.first(where: isOwnFactoryModel) else { return }
            let stored = own["api_key"] as? String ?? key
            try document.set(models.filter { !isOwnFactoryModel($0) }
                + factoryModelEntries(catalog: catalog, baseURL: baseURL, apiKey: isOwnKey(stored) ? key : stored), at: ["custom_models"])
            try save(document, to: url)
        }
    }

    private static func renewKey(_ document: inout JSONCDocument, at path: [String], key: String) throws {
        if let stored = document.value(path) as? String, isOwnKey(stored) { try document.set(key, at: path) }
    }

    static func openCodeModelEntries(catalog: [[String: Any]]) -> [String: Any] {
        var models: [String: Any] = [:]
        for entry in catalog where ModelProviderLabel.pickerOption(for: entry) != nil {
            guard let id = entry["id"] as? String else { continue }
            let name = ModelProviderLabel.tag(entry)["display_name"] as? String ?? id
            models[openCodeModelKey(id)] = openCodeModelEntry(id: id, displayName: name)
        }
        return models
    }

    static func codexModelEntries(catalog: [[String: Any]], nativeModels: [String: [String: Any]] = [:]) -> [[String: Any]] {
        catalog.enumerated().compactMap { index, entry in
            guard ModelProviderLabel.pickerOption(for: entry) != nil, let id = entry["id"] as? String else { return nil }
            let tagged = ModelProviderLabel.tag(entry)
            let reasoning = reasoningLevels(for: entry, nativeModels: nativeModels)
            let native = nativeModels[id]
            let defaultLevel = (native?["default_reasoning_level"] as? String).flatMap { level in
                reasoning.contains { $0["effort"] == level } ? level : nil
            } ?? (reasoning.contains { $0["effort"] == "medium" } ? "medium" : reasoning.first?["effort"] ?? "medium")
            return [
                "slug": id, "display_name": tagged["display_name"] ?? id,
                "description": tagged["description"] ?? "VibeRouter", "visibility": "list",
                "supported_in_api": true, "priority": index, "supported_reasoning_levels": reasoning,
                "default_reasoning_level": defaultLevel, "shell_type": "shell_command",
                "base_instructions": "You are a helpful coding assistant.",
                "truncation_policy": ["mode": "tokens", "limit": 10_000],
                "support_verbosity": false, "default_verbosity": "medium", "apply_patch_tool_type": "freeform",
                "input_modalities": ["text"], "effective_context_window_percent": 95,
                "context_window": entry["context_length"] ?? entry["context_window"] ?? native?["context_window"] ?? 128_000,
                "experimental_supported_tools": [],
            ]
        }
    }

    /// Effort levels the proxy can forward. Codex-only levels such as `ultra` have no proxy equivalent.
    static let forwardableEfforts = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// Codex models keep the levels Codex itself publishes; Kiro models get the levels its route forwards.
    static func reasoningLevels(for entry: [String: Any], nativeModels: [String: [String: Any]]) -> [[String: String]] {
        guard let id = entry["id"] as? String else { return [] }
        if id.hasPrefix(KiroDirectProvider.modelPrefix) {
            let upstream = String(id.dropFirst(KiroDirectProvider.modelPrefix.count))
            guard KiroDirectProvider.acceptsEffort(upstream) else { return [] }
            return ["low", "medium", "high", "xhigh", "max"]
                .filter { KiroDirectProvider.clampedEffort($0, model: upstream) == $0 }
                .map { ["effort": $0, "description": effortDescriptions[$0] ?? $0] }
        }
        let providers = (entry["providers"] as? [String] ?? []).map { $0.lowercased() }
        guard providers.contains("codex") || providers.contains("openai"),
              let levels = nativeModels[id]?["supported_reasoning_levels"] as? [[String: Any]] else { return [] }
        return levels.compactMap { level in
            guard let effort = level["effort"] as? String, forwardableEfforts.contains(effort) else { return nil }
            return ["effort": effort, "description": level["description"] as? String ?? effortDescriptions[effort] ?? effort]
        }
    }

    private static let effortDescriptions = [
        "low": "Fast responses with lighter reasoning",
        "medium": "Balances speed and reasoning depth for everyday tasks",
        "high": "Greater reasoning depth for complex problems",
        "xhigh": "Extra high reasoning depth for complex problems",
        "max": "Maximum reasoning depth for the hardest problems",
    ]

    /// Codex's own model cache, keyed by slug. It carries each model's real reasoning levels and window.
    static func nativeCodexModels(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: home.appendingPathComponent(".codex/models_cache.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else { return [:] }
        var bySlug: [String: [String: Any]] = [:]
        for model in models { if let slug = model["slug"] as? String, bySlug[slug] == nil { bySlug[slug] = model } }
        return bySlug
    }

    static func refreshedGeminiModels(root: [String: Any], catalog: [[String: Any]]) -> [String: Any] {
        var updated = root
        var configs = root["modelConfigs"] as? [String: Any] ?? [:]
        var aliases = configs["customAliases"] as? [String: Any] ?? [:]
        aliases = aliases.filter { !$0.key.hasPrefix(geminiAliasPrefix) }
        for entry in catalog where ModelProviderLabel.pickerOption(for: entry) != nil {
            guard let id = entry["id"] as? String else { continue }
            aliases[geminiAliasPrefix + id] = ["modelConfig": ["model": id]]
        }
        configs["customAliases"] = aliases
        updated["modelConfigs"] = configs
        return updated
    }
    static let geminiAliasPrefix = "viberouter/"

    /// T3 Code lists a provider instance's models from its `customModels`, which
    /// never refresh on their own. Every instance routed through this proxy gets
    /// the live catalog, so new models appear and turned-off ones disappear.
    static func refreshedT3Settings(root: [String: Any], catalog: [[String: Any]], proxyPort: Int,
                                    nativeModels: [String: [String: Any]] = [:],
                                    ports: Set<Int>? = nil, apiKey: String? = nil, withOldKey: String? = nil) -> [String: Any]? {
        guard var instances = root["providerInstances"] as? [String: Any] else { return nil }
        let ports = ports ?? [proxyPort]
        let aliases = claudeModelAliases(catalog: catalog)
        var changed = false
        for (id, value) in instances {
            guard var instance = value as? [String: Any], isT3ProxyInstance(instance, ports: ports) else { continue }
            var config = instance["config"] as? [String: Any] ?? [:]
            config["customModels"] = t3ModelEntries(catalog: catalog, driver: instance["driver"] as? String ?? "claudeAgent",
                                                    nativeModels: nativeModels)
            instance["config"] = config
            if let environment = instance["environment"] as? [[String: Any]], isRoutedT3Environment(environment, ports: ports) {
                instance["environment"] = environment.map { variable in
                    guard let text = variable["value"] as? String else { return variable }
                    var variable = variable
                    if let name = variable["name"] as? String, name.hasPrefix("ANTHROPIC_DEFAULT_"), let newest = aliases[name] {
                        variable["value"] = newest
                    } else if let apiKey, let name = variable["name"] as? String, holdsKey(name),
                              isOwnKey(text) || (id == withOldKey && variable["valueRedacted"] as? Bool == true) {
                        variable["value"] = apiKey
                        variable["valueRedacted"] = nil
                    } else if isLocalProxyURL(text, ports: ports), var url = URLComponents(string: text), url.port != proxyPort {
                        url.port = proxyPort
                        variable["value"] = url.string ?? text
                    }
                    return variable
                }
            }
            instances[id] = instance
            changed = true
        }
        guard changed else { return nil }
        var updated = root
        updated["providerInstances"] = instances
        return updated
    }

    /// T3 shows a reasoning selector for a custom model only when the entry carries
    /// `capabilities`. Models whose route forwards effort get one, keyed the way the
    /// instance's driver expects (`effort` for Claude Code, `reasoningEffort` for Codex).
    static func t3ModelEntries(catalog: [[String: Any]], driver: String = "claudeAgent",
                               nativeModels: [String: [String: Any]] = [:]) -> [[String: Any]] {
        catalog.compactMap { entry -> [String: Any]? in
            guard ModelProviderLabel.pickerOption(for: entry) != nil, let id = entry["id"] as? String else { return nil }
            var model: [String: Any] = ["slug": id, "name": ModelProviderLabel.shortName(for: entry)]
            if let capabilities = t3Capabilities(for: entry, driver: driver, nativeModels: nativeModels) {
                model["capabilities"] = capabilities
            }
            return model
        }
        .sorted { (($0["name"] as! String).lowercased(), $0["slug"] as! String) < (($1["name"] as! String).lowercased(), $1["slug"] as! String) }
    }

    private static let effortLabels = ["minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High",
                                       "xhigh": "Extra High", "max": "Max"]

    static func t3Capabilities(for entry: [String: Any], driver: String,
                               nativeModels: [String: [String: Any]]) -> [String: Any]? {
        let levels = reasoningLevels(for: entry, nativeModels: nativeModels).compactMap { $0["effort"] }
        guard !levels.isEmpty, let id = entry["id"] as? String else { return nil }
        let preferred = nativeModels[id]?["default_reasoning_level"] as? String
        let defaultLevel = levels.contains(preferred ?? "") ? preferred! : (levels.contains("medium") ? "medium" : levels[0])
        let options: [[String: Any]] = levels.map { level in
            var option: [String: Any] = ["id": level, "label": effortLabels[level] ?? level]
            if level == defaultLevel { option["isDefault"] = true }
            return option
        }
        return ["optionDescriptors": [[
            "id": driver == "codex" ? "reasoningEffort" : "effort",
            "label": "Reasoning", "type": "select", "options": options,
        ]]]
    }

    static func holdsKey(_ variable: String) -> Bool { variable.hasSuffix("_KEY") || variable.hasSuffix("_TOKEN") }

    static func isT3ProxyInstance(_ instance: [String: Any], ports: Set<Int>) -> Bool {
        let launchArgs = (instance["config"] as? [String: Any])?["launchArgs"] as? String ?? ""
        return isRoutedT3Environment(instance["environment"] as? [[String: Any]] ?? [], ports: ports)
            || launchArgs.contains("settings.viberouter.json")
    }

    private static func isRoutedT3Environment(_ environment: [[String: Any]], ports: Set<Int>) -> Bool {
        environment.contains { variable in
            guard let name = variable["name"] as? String, name.hasSuffix("_BASE_URL") || name.hasSuffix("_API_BASE"),
                  let value = variable["value"] as? String else { return false }
            return isLocalProxyURL(value, ports: ports)
        }
    }

    static func factoryModelEntries(catalog: [[String: Any]], baseURL: String, apiKey: String) -> [[String: Any]] {
        catalog.compactMap { entry in
            guard ModelProviderLabel.pickerOption(for: entry) != nil, let id = entry["id"] as? String else { return nil }
            return ["model_display_name": factoryPrefix + ModelProviderLabel.shortName(for: entry),
                    "model": id, "base_url": baseURL, "api_key": apiKey, "provider": "anthropic"]
        }
    }

    /// The names VibeRouter sets in Claude Code's environment.
    private static let claudeProxyKeys: Set<String> = Set([
        "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_MODEL",
        "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY", "CLAUDE_CODE_GATEWAY_HINT_HEADERS", "API_TIMEOUT_MS",
    ] + ["OPUS", "SONNET", "HAIKU"].flatMap { family in
        ["", "_NAME", "_DESCRIPTION"].map { "ANTHROPIC_DEFAULT_\(family)_MODEL" + $0 }
    })

    /// Removes proxy settings that may have been persisted by an older launcher. They are ours only
    /// when the address is this proxy: with any other address, or none, the values belong to a
    /// company gateway or to the user's own API key.
    static func stripProxySettingsFromMainClaudeSettings(in claudeDir: URL, ports: Set<Int> = [clientPort]) throws {
        let main = claudeDir.appendingPathComponent("settings.json")
        guard ToolFile.exists(main) else { return }
        var document = try documentForEditing(main)
        if let base = document.value(["env", "ANTHROPIC_BASE_URL"]) as? String, isLocalProxyURL(base, ports: ports) {
            for (name, value) in document.value(["env"]) as? [String: Any] ?? [:]
            where claudeProxyKeys.contains(name) && name != "API_TIMEOUT_MS" {
                // A key we did not write is the user's own, whatever address it sits beside.
                if name == "ANTHROPIC_API_KEY" || name == "ANTHROPIC_AUTH_TOKEN", !isOwnKey(value as? String ?? "") { continue }
                try document.remove(["env", name])
            }
            if (document.value(["env"]) as? [String: Any])?.isEmpty == true { try document.remove(["env"]) }
        }
        // Only this proxy has models with these names.
        if let model = document.value(["model"]) as? String, isKiroModel(model) {
            let backup = readDocument(URL(fileURLWithPath: main.path + backupSuffix))?.value(["model"]) as? String
            if let backup, !isKiroModel(backup) {
                try document.set(backup, at: ["model"])
            } else {
                try document.remove(["model"])
            }
        }
        let options = document.value(["modelPicker", "options"]) as? [[String: Any]] ?? []
        if options.contains(where: { ($0["model"] as? String).map(isKiroModel) == true }) { try document.remove(["modelPicker"]) }
        try save(document, to: main, mode: nil)
    }

    private static func isKiroModel(_ model: String) -> Bool { model.hasPrefix("kiro/") || model.hasPrefix("[Kiro]") }

    /// Provider key written into tools' configs. `legacyProviderKey` is the
    /// pre-rename name, still present in configs written by older builds.
    static let providerKey = "viberouter"
    static let legacyProviderKey = "vibeproxy"

    /// Anthropic-format IDs to pin, best first. Must be plain catalog IDs: the
    /// proxy has no provider-scoped `[Provider] model` namespace.
    static let anthropicModelPreferences = [
        "claude-sonnet-4-5-20250929",
        "claude-sonnet-4-6",
        "claude-opus-4-5-20251101",
        "claude-sonnet-4-20250514",
    ]

    static let openAIModelPreferences = [
        "gpt-5.5",
        "gpt-5.4",
        "gpt-5.4-mini",
    ]

    static func isReasoningModel(_ id: String) -> Bool {
        if id.contains("-thinking") { return true }
        if id.hasPrefix("claude-") { return id.contains("opus") || id.contains("sonnet") }
        if id.hasPrefix("gpt-5") { return true }
        if id.hasPrefix("grok-") { return !id.contains("non-reasoning") }
        return false
    }

    /// Context/output limits are deliberately omitted: nothing in the proxy or
    /// its catalog reports them, and a guessed window would silently truncate.
    static func openCodeModelEntry(id: String, displayName: String) -> [String: Any] {
        var entry: [String: Any] = ["name": displayName, "tool_call": true]
        if isReasoningModel(id) { entry["reasoning"] = true }
        return entry
    }

    /// OpenCode model keys cannot carry spaces or brackets.
    static func openCodeModelKey(_ id: String) -> String {
        id.replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
            .replacingOccurrences(of: " ", with: "-")
    }

    /// How many models the tools are offered now.
    static func modelCount() -> Int? {
        requestProxyModels(port: clientPort, key: LocalAPIKey.current)?.filter { ModelProviderLabel.pickerOption(for: $0) != nil }.count
    }

    private static func requestProxyModels(port: Int, key: String) -> [[String: Any]]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var models: [[String: Any]]?
        AppHTTP.session.dataTask(with: request) { data, response, _ in
            defer { sem.signal() }
            guard let data, (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["data"] as? [[String: Any]]
            else { return }
            models = list
        }.resume()
        _ = sem.wait(timeout: .now() + 2.5)
        return models
    }

    enum AutoconfigureError: LocalizedError {
        case unparseableConfig(String)
        case cannotWrite(String)
        case noModels
        case codexRejected
        case t3NotSetUp
        var errorDescription: String? {
            switch self {
            case .t3NotSetUp:
                return "T3 Code has no settings on this Mac yet. Open T3 Code once, then connect again."
            case .noModels:
                return "VibeRouter has no models to offer yet. Start the proxy, add an account, then connect again."
            case .unparseableConfig(let path):
                return "Nothing was changed, because \(path) has a mistake in it. Fix that file, then try again."
            case .cannotWrite(let path):
                return "VibeRouter could not save \(path). Check that you can change that file, then try again."
            case .codexRejected:
                return "Codex did not accept the setup, so it was taken out again. Run codex update in Terminal, then connect again. If it still fails, check ~/.codex/config.toml."
            }
        }
    }
}
