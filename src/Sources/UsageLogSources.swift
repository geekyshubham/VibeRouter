import Foundation

/// Every folder whose session logs count, including the ones VibeRouter itself creates.
struct UsageLogRoots {
    struct Folder: Equatable {
        let url: URL
        /// Written by a session that ran through VibeRouter, so any provider may have answered.
        var isRouted = false
    }

    var codex: [Folder] = []
    var claude: [Folder] = []
    var gemini: [Folder] = []

    static func current() -> UsageLogRoots {
        make(
            home: FileManager.default.homeDirectoryForCurrentUser,
            claudeConfigDir: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"],
            instances: AppInstanceManager.load()
        )
    }

    static func make(home: URL, claudeConfigDir: String? = nil, instances: [ManagedAppInstance] = []) -> UsageLogRoots {
        var roots = UsageLogRoots()
        func addCodex(_ folder: URL) {
            roots.codex.append(Folder(url: folder.appendingPathComponent("sessions")))
            roots.codex.append(Folder(url: folder.appendingPathComponent("archived_sessions")))
        }

        addCodex(home.appendingPathComponent(".codex"))
        // Claude Code reads CLAUDE_CONFIG_DIR in place of ~/.claude.
        if let configDir = claudeConfigDir?.trimmingCharacters(in: .whitespacesAndNewlines), !configDir.isEmpty {
            let url = URL(fileURLWithPath: configDir, isDirectory: true)
            roots.claude.append(Folder(
                url: url.appendingPathComponent("projects"),
                isRouted: url.lastPathComponent == ".claude-viberouter"
            ))
        }
        roots.claude.append(Folder(url: home.appendingPathComponent(".claude/projects")))
        roots.claude.append(Folder(url: home.appendingPathComponent(".config/claude/projects")))
        // The `claude-viberouter` launcher keeps its sessions apart from the user's own.
        roots.claude.append(Folder(url: home.appendingPathComponent(".claude-viberouter/projects"), isRouted: true))
        roots.gemini.append(Folder(url: home.appendingPathComponent(".gemini/tmp")))
        roots.gemini.append(Folder(url: home.appendingPathComponent(".config/gemini")))

        for instance in instances where !instance.userDataDir.isEmpty {
            let data = URL(fileURLWithPath: instance.userDataDir, isDirectory: true)
            switch instance.serviceType {
            case .codex: addCodex(data)
            case .claude: roots.claude.append(Folder(url: data.appendingPathComponent("projects")))
            case .gemini: roots.gemini.append(Folder(url: data.appendingPathComponent(".gemini/tmp")))
            default: break
            }
        }
        return roots
    }

    /// Files and folders of the tools whose usage the other readers collect.
    private static func otherSources(home: URL) -> [URL] {
        [
            ".kiro/sessions/cli", ".grok/sessions", ".copilot/jb", ".copilot/session-state",
            ".local/share/opencode/opencode.db", ".local/share/opencode/opencode.db-wal", ".opencode",
            ".gemini/antigravity-ide/conversations", ".antigravity-ide/conversations", ".antigravity/conversations",
            "Library/Application Support/Cursor/User/globalStorage", ".cursor/projects",
        ].map { home.appendingPathComponent($0) }
    }

    /// Whether any log changed after `date`. Stops at the first hit, and says yes when a tree is
    /// too large to check, since a needless scan costs less than a missed one.
    func hasActivity(
        since date: Date,
        otherSources: [URL] = Self.otherSources(home: FileManager.default.homeDirectoryForCurrentUser),
        budget: Int = 80_000
    ) -> Bool {
        var budget = budget
        for root in (codex + claude + gemini).map(\.url) + otherSources {
            if let modified = try? root.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified > date {
                return true
            }
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                budget -= 1
                if budget <= 0 { return true }
                if let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified > date {
                    return true
                }
            }
        }
        return false
    }
}

/// Works out which provider answered a request that a tool logged only by model name.
struct UsageRouting {
    /// What the log line itself says about who answered.
    enum Origin: UInt8 {
        case unknown, openAI, anthropic
    }

    /// OpenAI-compatible providers the user added, and the models each one lists.
    var modelsByProvider: [String: Set<String>] = [:]
    /// Models a signed-in account serves, which win over an added provider's copy.
    var reservedModels: Set<String> = []
    /// Gemini models come from the Antigravity login when there is one.
    var hasAntigravityLogin = false

    static func current() -> UsageRouting {
        let discovered = ProviderModelDiscovery.load()
        let logins = (try? FileManager.default.contentsOfDirectory(atPath: AppInstanceManager.authDirectory.path)) ?? []
        return UsageRouting(
            modelsByProvider: discovered.providers.mapValues { Set($0.models) },
            reservedModels: Set(discovered.reservedModelIDs ?? []),
            hasAntigravityLogin: logins.contains { $0.hasPrefix("antigravity-") }
        )
    }

    func provider(forModel model: String, origin: Origin, isRouted: Bool) -> String {
        if let slash = model.firstIndex(of: "/"), modelsByProvider[String(model[..<slash])] != nil {
            return String(model[..<slash])
        }
        let name = model.lowercased()
        let isClaude = ["claude", "opus", "sonnet", "haiku", "fable", "mythos"].contains { name.contains($0) }
        if origin == .openAI { return "codex" }
        if isClaude, origin == .anthropic { return "claude" }
        if !reservedModels.contains(model),
           let added = modelsByProvider.keys.sorted().first(where: { modelsByProvider[$0]?.contains(model) == true })
        {
            return added
        }
        // Anthropic stamps every reply with a request id; a routed Claude reply without one came from Antigravity.
        if isClaude { return isRouted ? "antigravity" : "claude" }
        if name.contains("gemini") { return hasAntigravityLogin ? "antigravity" : "gemini" }
        if name.contains("gpt") || name.contains("codex") || name.range(of: #"^o\d"#, options: .regularExpression) != nil { return "codex" }
        if name.contains("grok") { return "grok" }
        if name.contains("glm") { return "zai" }
        if name.contains("kimi") || name.contains("moonshot") { return "kimi" }
        if name.contains("qwen") { return "qwen" }
        return "other"
    }
}
