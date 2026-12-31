import CryptoKit
import Foundation

/// T3 Code's Antigravity provider and the account it runs as. `agy acp` signs in with agy's
/// Keychain login, which VibeRouter's account switch sets, so T3 follows the active account.
enum T3AntigravityInstances {
    static let mainInstanceID = "antigravity"
    static let accountMarker = "VIBEROUTER_ANTIGRAVITY_ACCOUNT"
    /// Providers an earlier build made, one per account.
    private static let retiredPrefix = "antigravity-vr-"
    private static let retiredKey = "viberouterRetired"
    private static let personalDomains: Set<String> = ["gmail.com", "googlemail.com"]

    static func displayName(for email: String) -> String {
        let domain = email.lowercased().split(separator: "@").last.map(String.init) ?? ""
        return (personalDomains.contains(domain) ? "Antigravity · " : "Antigravity Team · ") + email
    }

    /// `agy acp` 1.5.31 signs every profile in with the one login agy keeps in the Keychain, so
    /// per-account providers would all run as the same account. VibeRouter therefore names and tags
    /// T3's main Antigravity provider after the account agy is on. A new tag makes T3 restart that
    /// provider, so new sessions use the account just switched to.
    /// The per-account providers are turned off once; turning one back on sticks.
    static func refreshedSettings(root: [String: Any], activeEmail: String?) -> [String: Any]? {
        var instances = root["providerInstances"] as? [String: Any] ?? [:]
        var changed = false
        for (id, value) in instances where id.hasPrefix(retiredPrefix) {
            guard var instance = value as? [String: Any], instance[retiredKey] as? Bool != true else { continue }
            instance["enabled"] = false
            instance[retiredKey] = true
            instances[id] = instance
            changed = true
        }
        if let email = activeEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty,
           var main = instances[mainInstanceID] as? [String: Any], main["driver"] as? String == "antigravity" {
            let name = displayName(for: email)
            var environment = main["environment"] as? [[String: Any]] ?? []
            let tagged = environment.first { $0["name"] as? String == accountMarker }?["value"] as? String
            if tagged != email || main["displayName"] as? String != name {
                environment.removeAll { $0["name"] as? String == accountMarker }
                environment.append(["name": accountMarker, "value": email, "sensitive": false])
                main["environment"] = environment
                main["displayName"] = name
                instances[mainInstanceID] = main
                changed = true
            }
        }
        guard changed else { return nil }
        var updated = root
        updated["providerInstances"] = instances
        return updated
    }

    /// Keeps T3's Antigravity provider on the account agy is signed in to.
    static func sync(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     activeEmail: () -> String? = { AntigravityCLIToken.currentSnapshot()?.email }) {
        CLIHarnessAutoconfigure.syncLock.lock()
        defer { CLIHarnessAutoconfigure.syncLock.unlock() }
        guard T3Settings.isEnabled(home: home) else { return }
        do {
            var ledger = ToolLedger(home: home)
            let email = activeEmail()
            try T3Settings.update(home: home, ledger: &ledger) { refreshedSettings(root: $0, activeEmail: email) }
            try ledger.save()
        } catch {
            NSLog("[T3Antigravity] Could not update T3's settings: %@", error.localizedDescription)
        }
    }

    /// Takes out the account tag, puts the provider's name back, and removes the per-account
    /// providers that were ours unless the user turned one back on.
    static func removingOurEntries(from instances: [String: Any], ledger: ToolLedger) -> [String: Any] {
        var instances = instances
        for (id, value) in instances {
            guard var instance = value as? [String: Any] else { continue }
            if id.hasPrefix(retiredPrefix), instance[retiredKey] as? Bool == true {
                instance[retiredKey] = nil
                instances[id] = instance["enabled"] as? Bool == true ? instance : nil
                continue
            }
            guard let environment = instance["environment"] as? [[String: Any]],
                  let email = environment.first(where: { $0["name"] as? String == accountMarker })?["value"] as? String else { continue }
            instance["environment"] = environment.filter { $0["name"] as? String != accountMarker }
            if instance["displayName"] as? String == displayName(for: email) {
                if case .value(let name) = ledger.previous(T3Settings.ledgerKey, id + ".displayName") {
                    instance["displayName"] = name
                } else {
                    instance["displayName"] = nil
                }
            }
            instances[id] = instance
        }
        return instances
    }

    static func hasOurEntries(_ instances: [String: Any]) -> Bool {
        instances.values.contains { value in
            guard let instance = value as? [String: Any] else { return false }
            return instance[retiredKey] != nil
                || (instance["environment"] as? [[String: Any]])?.contains { $0["name"] as? String == accountMarker } == true
        }
    }
}

/// VibeRouter's edits to T3 Code's own settings file. They happen only while the user has the switch on.
enum T3Settings {
    static let ledgerKey = "t3"

    static func url(home: URL) -> URL { home.appendingPathComponent(".t3/userdata/settings.json") }

    static func isInstalled(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool { ToolFile.exists(url(home: home)) }

    /// Off for a new install. An install that was already keeping T3 Code in step stays on.
    static func isEnabled(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        var ledger = ToolLedger(home: home)
        if let decided = ledger.t3Enabled { return decided }
        guard let root = read(home: home)?.root else { return false }
        let enabled = hasOurEntries(root)
        ledger.set("t3Enabled", enabled)
        try? ledger.save()
        return enabled
    }

    // MARK: - The VibeRouter provider

    static func isConnected(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        guard let instances = read(home: home)?.root["providerInstances"] as? [String: Any], isEnabled(home: home) else { return false }
        let ports: Set<Int> = [CLIHarnessAutoconfigure.clientPort, ToolLedger(home: home).port ?? CLIHarnessAutoconfigure.defaultPort]
        return routed(instances, ports: ports).contains { (instances[$0] as? [String: Any])?["enabled"] as? Bool != false }
    }

    private static func routed(_ instances: [String: Any], ports: Set<Int>) -> [String] {
        instances.keys.filter { (instances[$0] as? [String: Any]).map { CLIHarnessAutoconfigure.isT3ProxyInstance($0, ports: ports) } == true }.sorted()
    }

    /// Adds a provider that runs Claude Code against VibeRouter, in a folder of its own so the
    /// user's Claude sign-in stays out of it. One that the user made before is turned on instead.
    static func connect(home: URL, baseURL: String, key: String, catalog: [[String: Any]], ports: Set<Int>, ledger: inout ToolLedger) throws {
        guard isInstalled(home: home) else { throw CLIHarnessAutoconfigure.AutoconfigureError.t3NotSetUp }
        guard read(home: home) != nil else { throw CLIHarnessAutoconfigure.AutoconfigureError.unparseableConfig(url(home: home).path) }
        let native = CLIHarnessAutoconfigure.nativeCodexModels(home: home)
        func models(_ driver: String) -> [[String: Any]] { CLIHarnessAutoconfigure.t3ModelEntries(catalog: catalog, driver: driver, nativeModels: native) }
        let variables = [
            "ANTHROPIC_BASE_URL": baseURL, "ANTHROPIC_API_KEY": key, "CLAUDE_CODE_AUTO_MODE_SERVER": "0",
            "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY": "1", "CLAUDE_CODE_GATEWAY_HINT_HEADERS": "1", "API_TIMEOUT_MS": "1800000",
        ].merging(CLIHarnessAutoconfigure.claudeModelAliases(catalog: catalog)) { ours, _ in ours }
        let provider: [String: Any] = [
            "driver": "claudeAgent", "displayName": "VibeRouter", "enabled": true,
            "config": ["binaryPath": "claude", "homePath": home.appendingPathComponent(".claude-viberouter").path, "customModels": models("claudeAgent")],
            "environment": variables.sorted { $0.key < $1.key }.map { ["name": $0.key, "value": $0.value, "sensitive": CLIHarnessAutoconfigure.holdsKey($0.key)] as [String: Any] },
        ]
        var created: String?
        try write(home: home, ledger: &ledger) { root in
            var instances = root["providerInstances"] as? [String: Any] ?? [:]
            let existing = routed(instances, ports: ports)
            created = nil
            if existing.isEmpty {
                let id = instances["viberouter"] == nil ? "viberouter" : "viberouter-" + UUID().uuidString.prefix(8).lowercased()
                instances[id] = provider
                created = id
            }
            // One that is off runs no sessions, so its models can change now. The others wait until T3 Code is idle.
            for id in existing {
                guard var instance = instances[id] as? [String: Any], instance["enabled"] as? Bool == false else { continue }
                var config = instance["config"] as? [String: Any] ?? [:]
                config["customModels"] = models(instance["driver"] as? String ?? "claudeAgent")
                instance["config"] = config
                instance["enabled"] = true
                instances[id] = instance
            }
            var updated = root
            updated["providerInstances"] = instances
            return updated
        }
        if let created { ledger.remember(ledgerKey, createdKey, created) }
        if created != nil { ledger.set(keyDigest, digest(key)) }
        ledger.set("t3Enabled", true)
    }

    /// T3 Code moves a key to its secret store and leaves the entry empty, so the file does not say
    /// which key it has. Returns our provider when that is an older one.
    static func providerWithOldKey(_ ledger: ToolLedger, key: String) -> String? {
        guard case .value(let id) = ledger.previous(ledgerKey, createdKey), ledger.root[keyDigest] as? String != digest(key) else { return nil }
        return id as? String
    }

    static func rememberKey(_ key: String, in ledger: inout ToolLedger) {
        if ledger.has(ledgerKey), case .value = ledger.previous(ledgerKey, createdKey) { ledger.set(keyDigest, digest(key)) }
    }

    private static let keyDigest = "t3KeyDigest"
    private static func digest(_ key: String) -> String { SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() }

    static func disconnect(home: URL) throws {
        let ports: Set<Int> = [CLIHarnessAutoconfigure.clientPort, ToolLedger(home: home).port ?? CLIHarnessAutoconfigure.defaultPort]
        try setEnabled(false, home: home)
        // What is left was made by the user, so it stays, but it would not work any more.
        var ledger = ToolLedger(home: home)
        try write(home: home, ledger: &ledger) { root in
            var instances = root["providerInstances"] as? [String: Any] ?? [:]
            for id in routed(instances, ports: ports) {
                guard var instance = instances[id] as? [String: Any] else { continue }
                instance["enabled"] = false
                instances[id] = instance
            }
            var updated = root
            updated["providerInstances"] = instances
            return updated
        }
    }

    private static let createdKey = "createdProvider"

    private static func write(home: URL, ledger: inout ToolLedger, _ change: ([String: Any]) -> [String: Any]?) throws {
        for _ in 0..<3 {
            if try update(home: home, ledger: &ledger, change: change) { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw CLIHarnessAutoconfigure.AutoconfigureError.cannotWrite(url(home: home).path)
    }

    /// Turning it off takes our entries out right away. T3 Code ends the sessions of a provider
    /// whose settings change, so the caller says so first.
    static func setEnabled(_ enabled: Bool, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        CLIHarnessAutoconfigure.syncLock.lock()
        defer { CLIHarnessAutoconfigure.syncLock.unlock() }
        var ledger = ToolLedger(home: home)
        if !enabled {
            let undo = ledger
            try write(home: home, ledger: &ledger) { removingOurEntries(from: $0, ledger: undo) }
            ledger.set(ledgerKey, nil)
            ledger.set(keyDigest, nil)
        }
        ledger.set("t3Enabled", enabled)
        try ledger.save()
    }

    /// Applies `change` to the settings T3 Code has on disk now. T3 Code writes this file too and
    /// there is no lock, so the file is read again just before writing and left alone if it changed.
    /// Returns false in that case; the next refresh tries again.
    @discardableResult
    static func update(home: URL, ledger: inout ToolLedger, change: ([String: Any]) -> [String: Any]?) throws -> Bool {
        guard let (data, root) = read(home: home) else { return true }
        guard let updated = change(root), !NSDictionary(dictionary: root).isEqual(to: updated) else {
            // The providers in this file carry the access key, whoever wrote it last.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ToolFile.resolved(url(home: home)).path)
            return true
        }
        let output = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let url = url(home: home)
        let backup = URL(fileURLWithPath: url.path + ".viberouter-bak")
        if !ToolFile.exists(backup) { try ToolFile.write(data, to: backup) }
        remember(before: root, after: updated, in: &ledger)
        guard (try? Data(contentsOf: url)) == data else { return false }
        try ToolFile.write(output, to: url)
        return true
    }

    private static func read(home: URL) -> (data: Data, root: [String: Any])? {
        guard let data = try? Data(contentsOf: url(home: home)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (data, root)
    }

    /// Values that already look like ours were written by a version that kept no record.
    private static func remember(before: [String: Any], after: [String: Any], in ledger: inout ToolLedger) {
        let old = before["providerInstances"] as? [String: Any] ?? [:]
        for (id, value) in after["providerInstances"] as? [String: Any] ?? [:] {
            guard let new = value as? [String: Any], let was = old[id] as? [String: Any] else { continue }
            if new["displayName"] as? String != was["displayName"] as? String, !T3AntigravityInstances.hasOurEntries([id: was]) {
                ledger.remember(ledgerKey, id + ".displayName", was["displayName"])
            }
            let models = (was["config"] as? [String: Any])?["customModels"] as? [[String: Any]]
            let newModels = (new["config"] as? [String: Any])?["customModels"] as? [[String: Any]]
            if (models ?? []) as NSArray != (newModels ?? []) as NSArray, models?.contains(where: isOurModel) != true {
                ledger.remember(ledgerKey, id + ".customModels", models)
            }
        }
    }

    /// Our model names start with the service that supplies them, such as "[Kiro] Claude Opus 5.5".
    private static func isOurModel(_ model: [String: Any]) -> Bool {
        guard let name = model["name"] as? String else { return false }
        return name.hasPrefix("[") && name.contains("] ")
    }

    static func hasOurEntries(_ root: [String: Any]) -> Bool {
        let instances = root["providerInstances"] as? [String: Any] ?? [:]
        return T3AntigravityInstances.hasOurEntries(instances) || instances.values.contains { value in
            guard let instance = value as? [String: Any],
                  CLIHarnessAutoconfigure.isT3ProxyInstance(instance, ports: [CLIHarnessAutoconfigure.clientPort, CLIHarnessAutoconfigure.defaultPort])
            else { return false }
            return ((instance["config"] as? [String: Any])?["customModels"] as? [[String: Any]])?.contains(where: isOurModel) == true
        }
    }

    static func removingOurEntries(from root: [String: Any], ledger: ToolLedger) -> [String: Any] {
        guard let instances = root["providerInstances"] as? [String: Any] else { return root }
        var kept = T3AntigravityInstances.removingOurEntries(from: instances, ledger: ledger)
        let ports: Set<Int> = [CLIHarnessAutoconfigure.clientPort, ledger.port ?? CLIHarnessAutoconfigure.defaultPort]
        if case .value(let id) = ledger.previous(ledgerKey, createdKey), let id = id as? String { kept[id] = nil }
        for (id, value) in kept {
            guard var instance = value as? [String: Any], CLIHarnessAutoconfigure.isT3ProxyInstance(instance, ports: ports),
                  var config = instance["config"] as? [String: Any], let models = config["customModels"] as? [[String: Any]] else { continue }
            let added = models.filter { !isOurModel($0) }
            if case .value(let previous) = ledger.previous(ledgerKey, id + ".customModels") {
                let old = previous as? [[String: Any]] ?? []
                config["customModels"] = old + added.filter { model in !old.contains { NSDictionary(dictionary: $0).isEqual(to: model) } }
            } else if added.isEmpty, case .absent = ledger.previous(ledgerKey, id + ".customModels") {
                config["customModels"] = nil
            } else {
                config["customModels"] = added
            }
            instance["config"] = config
            kept[id] = instance
        }
        var updated = root
        updated["providerInstances"] = kept
        return updated
    }
}
