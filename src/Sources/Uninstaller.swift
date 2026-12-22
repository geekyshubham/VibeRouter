import AppKit
import ServiceManagement

/// Removes everything VibeRouter put on this Mac. It works from named files and folders of our own,
/// never from a search, so another product's files cannot be caught by it.
struct Uninstaller {
    struct Choices: Equatable {
        /// `~/.cli-proxy-api` is also used by VibeProxy and CLIProxyAPI, so this is never assumed.
        var deleteAccounts = false
        /// Separate app copies, and the chats of tools started through VibeRouter.
        var deleteChats = false
    }

    struct Item: Identifiable, Equatable {
        let title: String
        let detail: String
        var paths: [URL] = []
        /// Keychain items as service and account.
        var keychain: [KeychainItem] = []
        var id: String { title }
    }

    struct KeychainItem: Equatable {
        let service: String
        var account: String?
    }

    var home = FileManager.default.homeDirectoryForCurrentUser
    var choices = Choices()
    /// VibeProxy keeps its accounts and running config in the same folder as VibeRouter.
    var sharesAccountFolder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.vibeproxy.app") != nil

    private var support: URL { home.appendingPathComponent("Library/Application Support/VibeRouter") }
    private var accounts: URL { home.appendingPathComponent(".cli-proxy-api") }
    private var instancesFolder: URL { support.appendingPathComponent("instances") }
    private var desktopSessions: URL { support.appendingPathComponent("claude-desktop-sessions") }

    // MARK: - What will go

    var connectedTools: [CLIHarness.Kind] { CLIHarness.Kind.allCases.filter { CLIHarnessAutoconfigure.isConnected($0, home: home) } }

    /// The files and Keychain items to delete, in the order shown to the user.
    func items() -> [Item] {
        var items: [Item] = []
        func add(_ title: String, _ detail: String, _ paths: [URL], keychain: [KeychainItem] = []) {
            let found = paths.filter(Self.isPresent)
            if !found.isEmpty || !keychain.isEmpty { items.append(Item(title: title, detail: detail, paths: found, keychain: keychain)) }
        }
        add("The viberouter command", "The link in ~/.local/bin", [commandLink].compactMap { $0 })
        if choices.deleteChats {
            add("Separate app copies", "The copies you made in VibeRouter, with their sign-ins and chats",
                [instancesFolder, support.appendingPathComponent("app-instances.json")], keychain: managedInstances.flatMap(keychainItems))
            let folders = [".claude-viberouter", ".gemini-viberouter"].map(home.appendingPathComponent)
            add("Chats started through VibeRouter", "The history of claude-viberouter and gemini-viberouter", folders,
                keychain: Self.isPresent(folders[0]) ? [KeychainItem(service: InstanceSessions.claudeKeychainService(configDir: folders[0].path))] : [])
        }
        if choices.deleteAccounts {
            add("Saved accounts", "\(accountFiles.count) sign-ins and keys in ~/.cli-proxy-api, and saved Claude app sessions",
                accountFiles + accountBackups + [desktopSessions])
        }
        add("VibeRouter's settings and usage history", "Preferences, usage records and tool connection records", settingsPaths)
        add("Proxy settings", "The proxy's settings\(mayShareLogs ? "" : ", logs") and access key in ~/.cli-proxy-api", proxyFiles)
        add("Logs and temporary files", "In your Library folder", temporaryPaths)
        add("Old backups", "Copies of other tools' settings that VibeRouter made, ending in .viberouter-bak", backupPaths)
        return items
    }

    /// What stays because of the choices, so nothing is left behind without saying so.
    func kept() -> [String] {
        var kept: [String] = []
        if !choices.deleteAccounts {
            if !accountFiles.isEmpty { kept.append("Saved accounts in ~/.cli-proxy-api: \(accountFiles.count)") }
            if Self.isPresent(desktopSessions) { kept.append("Saved Claude app sessions in ~/Library/Application Support/VibeRouter") }
        }
        if mayShareLogs, Self.isPresent(accounts.appendingPathComponent("logs")) {
            kept.append("Proxy logs in ~/.cli-proxy-api, because another app may write there too")
        }
        if !choices.deleteChats {
            if Self.isPresent(instancesFolder) { kept.append("Separate app copies in ~/Library/Application Support/VibeRouter/instances") }
            for name in [".claude-viberouter", ".gemini-viberouter"] where Self.isPresent(home.appendingPathComponent(name)) { kept.append("Chats in ~/\(name)") }
        }
        return kept
    }

    private static func isPresent(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    private func contents(_ folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted().map(folder.appendingPathComponent)
    }

    /// Only a link into our own app. A file, or a link to anything else, is not ours.
    private var commandLink: URL? {
        let link = home.appendingPathComponent(".local/bin/viberouter")
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        return target?.contains("VibeRouter.app/Contents/MacOS/") == true ? link : nil
    }

    private var managedInstances: [ManagedAppInstance] {
        let data = try? Data(contentsOf: support.appendingPathComponent("app-instances.json"))
        return data.flatMap { try? JSONDecoder().decode([ManagedAppInstance].self, from: $0) } ?? []
    }

    /// The main items of Claude Code, Codex and Antigravity belong to those apps and stay.
    private func keychainItems(for instance: ManagedAppInstance) -> [KeychainItem] {
        let folder = URL(fileURLWithPath: instance.userDataDir)
        guard folder.path.hasPrefix(instancesFolder.path + "/") else { return [] }
        switch instance.serviceType {
        case .claude: return [KeychainItem(service: InstanceSessions.claudeKeychainService(configDir: folder.path))]
        case .codex: return [KeychainItem(service: CodexWorkspaceCredentials.keychainService,
                                          account: CodexWorkspaceCredentials.keychainAccountName(codexHome: folder))]
        default: return []
        }
    }

    private var accountFiles: [URL] {
        contents(accounts).filter { url in
            guard url.pathExtension == "json", !url.lastPathComponent.hasPrefix("."), let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return root["type"] is String
        }
    }

    private var accountBackups: [URL] { contents(accounts).filter { $0.lastPathComponent.hasSuffix(".json.viberouter-bak") } }

    private var proxyFiles: [URL] {
        let own = ["local-api-key.txt", "management-key.txt", ".accept-shared-key", ".shared-key-decided", ".viberouter-accounts.lock", ".viberouter-deleted-seats.json"]
        return (own + (sharesAccountFolder ? [] : ["merged-config.yaml"]) + (mayShareLogs ? [] : ["static", "logs"]))
            .map(accounts.appendingPathComponent)
    }

    /// A config.yaml there means CLIProxyAPI is set up too, and it writes the same two folders.
    private var mayShareLogs: Bool { sharesAccountFolder || Self.isPresent(accounts.appendingPathComponent("config.yaml")) }

    private var settingsPaths: [URL] {
        let separate = [instancesFolder, desktopSessions, support.appendingPathComponent("app-instances.json")].map(\.lastPathComponent)
        return contents(support).filter { !separate.contains($0.lastPathComponent) }
            + [home.appendingPathComponent("Library/Preferences/\(ToolLauncher.appBundleID).plist")]
    }

    private var temporaryPaths: [URL] {
        [
            "Logs/VibeRouter", "Caches/VibeRouter", "Caches/com.viberouter.app",
            "HTTPStorages/com.viberouter.app", "HTTPStorages/com.viberouter.app.binarycookies",
            "HTTPStorages/viberouter", "HTTPStorages/viberouter.binarycookies",
        ].map { home.appendingPathComponent("Library").appendingPathComponent($0) }
    }

    private var backupPaths: [URL] {
        [
            ".claude/settings.json", ".claude/settings.viberouter.json", ".claude/.credentials.json", ".claude/.claude.json", ".claude.json",
            ".codex/config.toml", ".codex/auth.json", ".config/opencode/opencode.json", ".config/opencode/opencode.jsonc",
            ".gemini/settings.json", ".gemini/oauth_creds.json", ".gemini/google_accounts.json", ".factory/config.json",
            ".antigravity_cockpit/current_account.json", ".t3/userdata/settings.json",
        ].map { home.appendingPathComponent($0 + ".viberouter-bak") }
    }

    // MARK: - Removing it

    /// Undoes the tool connections and deletes the listed files. Returns a sentence for each thing
    /// that could not be removed; one failure does not stop the rest.
    func remove(reclaim: (ManagedAppInstance) -> Void, deleteKeychainItem: (KeychainItem) -> Void) -> [String] {
        // Listed before disconnecting, which deletes the records some of these come from.
        let items = items()
        var problems: [String] = []
        for kind in connectedTools {
            do { try CLIHarnessAutoconfigure.disconnect(kind, home: home) }
            catch { problems.append("\(kind.displayName) is still connected. \(error.localizedDescription)") }
        }
        // Commands left by a setup whose settings file is already gone.
        for launcher in ToolLauncher.allCases { try? launcher.remove(home: home) }
        if T3Settings.isEnabled(home: home) {
            do { try T3Settings.setEnabled(false, home: home) }
            catch { problems.append("T3 Code still has VibeRouter's entries. \(error.localizedDescription)") }
        }
        // A copy can hold a newer sign-in than the saved account; hand it back before it goes.
        if choices.deleteChats, !choices.deleteAccounts { managedInstances.forEach(reclaim) }
        for item in items {
            item.keychain.forEach(deleteKeychainItem)
            for path in item.paths where Self.isPresent(path) {
                do { try FileManager.default.removeItem(at: path) }
                catch { problems.append("Could not delete \(path.path). \(error.localizedDescription)") }
            }
        }
        // Disconnecting saves this again.
        try? ToolFile.remove(ToolLedger.url(home: home))
        for folder in [support, accounts] where contents(folder).isEmpty && Self.isPresent(folder) {
            try? FileManager.default.removeItem(at: folder)
        }
        return problems
    }

    /// The whole uninstall for the running app. Everything here works on the real home folder.
    @MainActor
    static func run(choices: Choices) async -> [String] {
        let uninstaller = Uninstaller(choices: choices)
        // The proxy would write its settings again while they are being deleted.
        DistributedNotificationCenter.default().postNotificationName(
            VibeRouterDistributedCommand.serverStop, object: nil, userInfo: nil, deliverImmediately: true)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        var problems = await Task.detached {
            uninstaller.remove(reclaim: { _ = AppInstanceManager.delete($0) }, deleteKeychainItem: deleteFromKeychain)
        }.value
        if SMAppService.mainApp.status == .enabled {
            do { try await SMAppService.mainApp.unregister() }
            catch { problems.append("VibeRouter is still in your login items. Remove it in System Settings, General, Login Items.") }
        }
        UserDefaults.standard.removePersistentDomain(forName: ToolLauncher.appBundleID)
        return problems
    }

    /// Claude Code and Codex items were made with Apple's `security` tool or by this app; the tool can delete both.
    static func deleteFromKeychain(_ item: KeychainItem) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: NativeKeychain.SecurityTool.path)
        process.arguments = ["delete-generic-password", "-s", item.service] + (item.account.map { ["-a", $0] } ?? [])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    /// Waits for the app to quit, then clears what it saved on its way out. `$2` is our Application
    /// Support folder, where copies and saved sessions may have been kept; the rest go whole.
    static let sweepScript = """
    while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
    support=$2; shift 2
    defaults delete \(ToolLauncher.appBundleID) 2>/dev/null
    rm -rf -- "$@"
    [ -d "$support" ] || exit 0
    find "$support" -mindepth 1 -maxdepth 1 ! -name instances ! -name app-instances.json ! -name claude-desktop-sessions -exec rm -rf {} +
    rmdir "$support" 2>/dev/null
    """

    func sweepArguments(waitingFor pid: Int32) -> [String] {
        ["-c", Self.sweepScript, "sh", String(pid), support.path] + (temporaryPaths + proxyFiles).map(\.path)
    }

    @MainActor
    static func quit() {
        let sweep = Process()
        sweep.executableURL = URL(fileURLWithPath: "/bin/sh")
        sweep.arguments = Uninstaller().sweepArguments(waitingFor: ProcessInfo.processInfo.processIdentifier)
        try? sweep.run()
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        NSApp.terminate(nil)
    }
}
