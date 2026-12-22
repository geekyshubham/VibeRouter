import CryptoKit
import Foundation
import Yams

/// Keeps what the user changed in the web console. The console edits `merged-config.yaml`, which
/// VibeRouter writes again on every start and every settings change. So before writing, the file is
/// compared with what VibeRouter wrote last time, and the differences are saved as an overlay that
/// `ConfigComposer` puts over the bundled settings and the user's own `config.yaml`.
enum ConsoleSettings {
    static let overlayFilename = "console-settings.yaml"
    static let baselineFilename = "merged-config.baseline.yaml"

    /// Decided by VibeRouter alone, so an edit to these is never kept.
    static let appOwnedKeys: Set<String> = ["host", "port", "auth-dir", "remote-management", "passthrough-headers", "tls"]

    /// Set on an overlay entry of `openai-compatibility` that the console deleted.
    static let removedKey = "removed"
    static let removedModelsKey = "removed-models"
    static let providersKey = "openai-compatibility"

    /// What VibeRouter adds to the configuration by itself. None of it is a choice the user made.
    struct Injected {
        var accessKeys: Set<String> = []
        /// The settings before VibeRouter added anything: bundled, `config.yaml` and earlier console edits.
        var base: [String: Any] = [:]
        var proxyPort = ProxyPorts.client
        /// OAuth providers that are switched off in the app.
        var disabledOAuthProviders: Set<String> = []
        /// Provider ID to the API keys stored by the app.
        var providerKeys: [String: Set<String>] = [:]
    }

    // MARK: - Reading the console's edits

    /// The overlay after adding what changed between `baseline` (from `baseline(of:)`) and `runtime`.
    static func capture(
        runtime: [String: Any], baseline: [String: Any], overlay: [String: Any], injected: Injected
    ) -> [String: Any] {
        var result = overlay
        let hashed = Self.baseline(of: runtime)
        for key in Set(hashed.keys).union(baseline.keys) where !appOwnedKeys.contains(key) && !ConfigComposer.unreadKeys.contains(key) {
            guard !same(hashed[key], baseline[key]) else { continue }
            switch key {
            case "api-keys":
                // A key we issued before and have replaced since is in the baseline but not in the base.
                let chosen = Set(ConfigComposer.stringArray(injected.base[key]))
                let written = Set(ConfigComposer.stringArray(baseline[key]))
                result[key] = ConfigComposer.stringArray(runtime[key]).filter {
                    !injected.accessKeys.contains($0) && (chosen.contains($0) || !written.contains(hash($0)))
                }
            case "claude-api-key":
                result[key] = ConfigComposer.stringKeyedDictionaryArray(runtime[key])
                    .filter { !ConfigComposer.isKiroBridge($0, proxyPort: injected.proxyPort) }
            case "oauth-excluded-models":
                var changes = result[key] as? [String: Any] ?? [:]
                let now = dictionary(runtime[key]), before = dictionary(baseline[key])
                for provider in Set(now.keys).union(before.keys) where !same(now[provider], before[provider]) {
                    var models = ConfigComposer.stringArray(now[provider])
                    if injected.disabledOAuthProviders.contains(provider) { models.removeAll { $0 == "*" } }
                    changes[provider] = models
                }
                result[key] = changes
            case providersKey:
                result[key] = captureProviders(
                    runtime: runtime[key], hashed: hashed[key], baseline: baseline[key],
                    overlay: ConfigComposer.stringKeyedDictionaryArray(overlay[key]), injected: injected
                )
            default:
                result[key] = changes(from: baseline[key], to: runtime[key], hashed: hashed[key], over: overlay[key])
            }
        }
        return result
    }

    /// Stands in for a baseline the first time, when only the settings an older version would have written
    /// are known. Only clear additions and changes count then; what is missing may simply be new.
    static func firstBaseline(runtime: [String: Any], composed: [String: Any], injected: Injected) -> [String: Any] {
        let found = Self.baseline(of: runtime)
        var result = Self.baseline(of: composed).filter { found[$0.key] != nil }
        let userKeys = { (root: [String: Any]) in ConfigComposer.stringArray(root["api-keys"]).filter { !injected.accessKeys.contains($0) } }
        if userKeys(runtime) == userKeys(composed) { result["api-keys"] = found["api-keys"] }
        let userEntries = { (root: [String: Any]) in
            ConfigComposer.stringKeyedDictionaryArray(root["claude-api-key"]).filter { !ConfigComposer.isKiroBridge($0, proxyPort: injected.proxyPort) }
        }
        if same(userEntries(runtime), userEntries(composed)) { result["claude-api-key"] = found["claude-api-key"] }
        let known = byName(composed[providersKey])
        result[providersKey] = byName(found[providersKey]).filter { known[$0.key] != nil }.map(\.value)
        return result
    }

    /// Provider keys stored by the app that the console removed, so the app can switch them off too.
    static func removedProviderKeys(runtime: [String: Any], baseline: [String: Any], injected: Injected) -> [(provider: String, key: String)] {
        let before = byName(baseline[providersKey]), now = byName(runtime[providersKey])
        return injected.providerKeys.flatMap { provider, keys -> [(String, String)] in
            // A provider that is gone altogether is a deleted provider, not a list of deleted keys.
            guard let old = before[provider], let new = now[provider] else { return [] }
            let written = Set(apiKeys(old))
            let present = Set(apiKeys(new))
            return keys.filter { written.contains(hash($0)) && !present.contains($0) }.sorted().map { (provider, $0) }
        }
    }

    private static func captureProviders(
        runtime: Any?, hashed: Any?, baseline: Any?, overlay: [[String: Any]], injected: Injected
    ) -> [[String: Any]] {
        let now = byName(runtime), nowHashed = byName(hashed), before = byName(baseline)
        var result = byName(overlay)
        for name in Set(now.keys).union(before.keys) where !same(nowHashed[name], before[name]) {
            guard let entry = now[name] else {
                result[name] = ["name": name, removedKey: true]
                continue
            }
            var change = result[name].flatMap { $0[removedKey] == nil ? $0 : nil } ?? ["name": name]
            let old = before[name] ?? [:], hashedEntry = nowHashed[name] ?? [:]
            for field in Set(entry.keys).union(old.keys) where !same(hashedEntry[field], old[field]) {
                switch field {
                case "name":
                    continue
                case "api-key-entries":
                    // Some stored keys are exchanged for short-lived ones, so an injected key is any that
                    // was written last time without being in the base.
                    let stored = injected.providerKeys[name] ?? []
                    let chosen = Set(apiKeys(byName(injected.base[providersKey])[name] ?? [:]))
                    let written = Set(apiKeys(old))
                    change[field] = ConfigComposer.stringKeyedDictionaryArray(entry[field]).filter {
                        let key = $0["api-key"] as? String ?? ""
                        return !stored.contains(key) && (chosen.contains(key) || !written.contains(hash(key)))
                    }
                case "models" where before[name] != nil:
                    let models = ConfigComposer.stringKeyedDictionaryArray(entry[field])
                    let oldModels = ConfigComposer.stringKeyedDictionaryArray(old[field])
                    let kept = models.filter { model in !oldModels.contains { same($0, model) } }
                    let names = Set(models.map(modelID))
                    // Only the difference: most of the list is discovered and changes with the provider.
                    let earlier = ConfigComposer.stringKeyedDictionaryArray(change[field])
                        .filter { model in names.contains(modelID(model)) && !kept.contains { modelID($0) == modelID(model) } }
                    change[field] = earlier + kept
                    let gone = Set(oldModels.map(modelID)).subtracting(names)
                    change[removedModelsKey] = Set(ConfigComposer.stringArray(change[removedModelsKey])).union(gone).subtracting(names).sorted()
                default:
                    change[field] = entry[field] ?? NSNull()
                }
            }
            result[name] = change
        }
        return result.values.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    }

    /// The smallest set of values that turns `old` into `new`; `NSNull` marks one that was removed.
    private static func changes(from old: Any?, to new: Any?, hashed: Any?, over overlay: Any?) -> Any {
        guard let new else { return NSNull() }
        guard let newFields = ConfigComposer.stringKeyedDictionary(new), let hashedFields = hashed.flatMap(ConfigComposer.stringKeyedDictionary) else { return new }
        let oldFields = dictionary(old)
        var result = dictionary(overlay)
        for key in Set(newFields.keys).union(oldFields.keys) where !same(hashedFields[key], oldFields[key]) {
            result[key] = changes(from: oldFields[key], to: newFields[key], hashed: hashedFields[key], over: result[key])
        }
        return result
    }

    // MARK: - Applying them

    /// Puts the overlay over the base settings, before VibeRouter adds its own entries.
    static func applying(_ overlay: [String: Any], to root: [String: Any]) -> [String: Any] {
        var result = root
        for (key, value) in overlay where !appOwnedKeys.contains(key) {
            if key == providersKey {
                result[key] = applyingProviders(ConfigComposer.stringKeyedDictionaryArray(value), to: ConfigComposer.stringKeyedDictionaryArray(root[key]))
            } else {
                result[key] = merged(root[key], with: value)
            }
        }
        return result
    }

    private static func merged(_ base: Any?, with change: Any) -> Any? {
        if change is NSNull { return nil }
        guard let fields = ConfigComposer.stringKeyedDictionary(change) else { return change }
        var result = dictionary(base)
        for (key, value) in fields { result[key] = merged(result[key], with: value) }
        return result
    }

    private static func applyingProviders(_ changes: [[String: Any]], to base: [[String: Any]]) -> [[String: Any]] {
        var entries = base
        for change in changes {
            guard let name = change["name"] as? String else { continue }
            let index = entries.firstIndex { ($0["name"] as? String)?.trimmingCharacters(in: .whitespaces) == name }
            if change[removedKey] as? Bool == true {
                if let index { entries.remove(at: index) }
                continue
            }
            var entry = index.map { entries[$0] } ?? [:]
            for (field, value) in change where field != "models" { entry[field] = value is NSNull ? nil : value }
            if let models = change["models"] {
                let changed = ConfigComposer.stringKeyedDictionaryArray(models)
                let ids = Set(changed.map(modelID))
                entry["models"] = ConfigComposer.stringKeyedDictionaryArray(entry["models"]).filter { !ids.contains(modelID($0)) } + changed
            }
            if let index { entries[index] = entry } else { entries.append(entry) }
        }
        return entries
    }

    /// Takes out the models the console removed. Runs last, because model discovery adds them back.
    static func removingModels(from root: [String: Any]) -> [String: Any] {
        guard root[providersKey] != nil else { return root }
        var result = root
        result[providersKey] = ConfigComposer.stringKeyedDictionaryArray(root[providersKey]).map { entry in
            var entry = entry
            guard let removed = entry.removeValue(forKey: removedModelsKey) else { return entry }
            let ids = Set(ConfigComposer.stringArray(removed))
            entry["models"] = ConfigComposer.stringKeyedDictionaryArray(entry["models"]).filter { !ids.contains(modelID($0)) }
            return entry
        }
        return result
    }

    /// Providers the console added. They are kept without an API key, which a local server does not need.
    static func addedProviderIDs(_ overlay: [String: Any]) -> Set<String> {
        Set(ConfigComposer.stringKeyedDictionaryArray(overlay[providersKey]).compactMap { entry in
            entry["base-url"] is String ? entry["name"] as? String : nil
        })
    }

    // MARK: - Comparing

    /// `root` with every secret replaced by a hash, to compare against later without a second copy of the keys.
    static func baseline(of root: [String: Any]) -> [String: Any] {
        root.filter { !appOwnedKeys.contains($0.key) }.reduce(into: [:]) { $0[$1.key] = hashingSecrets($1.value, key: $1.key) }
    }

    private static let secretKeys: Set<String> = [
        "api-key", "api-keys", "api-key-account-ids", "upstream-api-key", "upstream-api-keys", "headers", "proxy-url",
    ]

    private static func hashingSecrets(_ value: Any, key: String) -> Any {
        if secretKeys.contains(key) {
            if let list = value as? [Any] { return list.map { hash($0 as? String ?? canonicalText($0)) } }
            // An empty value stays recognisable as empty.
            return canonical(value) == nil ? value : hash(value as? String ?? canonicalText(value))
        }
        if let fields = ConfigComposer.stringKeyedDictionary(value) {
            return fields.reduce(into: [String: Any]()) { $0[$1.key] = hashingSecrets($1.value, key: $1.key) }
        }
        if let list = value as? [Any] { return list.map { hashingSecrets($0, key: "") } }
        return value
    }

    private static func hash(_ text: String) -> String {
        "sha256:" + SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The backend adds empty fields and drops defaults when it saves, so nothing, false, 0 and an
    /// empty list count as the same value.
    private static func canonical(_ value: Any?) -> Any? {
        guard let value, !(value is NSNull) else { return nil }
        if let fields = ConfigComposer.stringKeyedDictionary(value) {
            let kept = fields.compactMapValues(canonical)
            return kept.isEmpty ? nil : kept
        }
        if let list = value as? [Any] { return list.isEmpty ? nil : list.map { canonical($0) ?? NSNull() } }
        if let text = value as? String { return text.isEmpty ? nil : text }
        if let flag = value as? Bool, type(of: value) == Bool.self { return flag ? true : nil }
        if let number = value as? NSNumber { return number.doubleValue == 0 ? nil : number }
        return String(describing: value)
    }

    private static func canonicalText(_ value: Any?) -> String {
        guard let value = canonical(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool { canonicalText(a) == canonicalText(b) }

    private static func dictionary(_ value: Any?) -> [String: Any] { value.flatMap(ConfigComposer.stringKeyedDictionary) ?? [:] }

    private static func byName(_ value: Any?) -> [String: [String: Any]] {
        ConfigComposer.stringKeyedDictionaryArray(value).reduce(into: [:]) { result, entry in
            if let name = entry["name"] as? String { result[name] = entry }
        }
    }

    private static func apiKeys(_ entry: [String: Any]) -> [String] {
        ConfigComposer.stringKeyedDictionaryArray(entry["api-key-entries"]).compactMap { $0["api-key"] as? String }
    }

    private static func modelID(_ model: [String: Any]) -> String {
        "\(model["name"] as? String ?? "")\n\(model["alias"] as? String ?? model["name"] as? String ?? "")"
    }

    // MARK: - Files

    /// A YAML mapping, or nil when the file is missing, unreadable or being rewritten right now.
    static func load(_ url: URL) -> [String: Any]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), let value = try? Yams.load(yaml: text) else { return nil }
        return ConfigComposer.stringKeyedDictionary(value)
    }

    /// The backend empties the file for an instant while it saves, so an incomplete one is read again.
    static func loadRuntime(_ url: URL) -> [String: Any]? {
        for attempt in 0..<5 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            if let root = load(url), root["auth-dir"] != nil { return root }
        }
        return nil
    }

    static func save(_ root: [String: Any], to url: URL) throws {
        try PrivateFile.write(Data(Yams.dump(object: root, sortKeys: true).utf8), to: url)
    }
}

/// Files that hold keys. They are created readable by the owner only, so there is no moment when
/// another user of this Mac can open them.
enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        try makeFolder(url.deletingLastPathComponent())
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // An older version may have created it open to everyone.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}
