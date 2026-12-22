import Foundation

/// VibeRouter was called VibeProxy up to 1.3.1. The rename changed the preferences domain and
/// the data folder, so an upgraded app started with default settings and no usage history.
enum LegacyMigration {
    static let legacyDomain = "com.vibeproxy.app"
    private static let doneKey = "legacyImport.done"
    /// Only settings this app still reads. Anything else in the old domain stays behind.
    private static let keys: Set<String> = ["enabledProviders", "vercelGatewayEnabled", "vercelApiKey"]
    private static let keyPrefix = "ultra."
    private static let usageFiles = ["usage-daily.json", "usage-daily.v2.bak.json"]

    /// Call once per launch, before anything reads a preference or the usage history.
    /// The old files are left alone, because the original VibeProxy may still use them.
    static func run(
        defaults: UserDefaults = .standard,
        legacyPreferences: [String: Any]? = UserDefaults.standard.persistentDomain(forName: legacyDomain),
        supportFolder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    ) {
        guard !defaults.bool(forKey: doneKey) else { return }
        for (key, value) in legacyPreferences ?? [:]
        where (keys.contains(key) || key.hasPrefix(keyPrefix)) && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        do {
            try importUsage(from: supportFolder.appendingPathComponent("VibeProxy"), to: supportFolder.appendingPathComponent("VibeRouter"))
            defaults.set(true, forKey: doneKey)
        } catch {
            NSLog("[LegacyMigration] Could not import the VibeProxy usage history; trying again at the next launch: %@", error.localizedDescription)
        }
    }

    private static func importUsage(from old: URL, to new: URL) throws {
        let files = FileManager.default
        // A history that has already started here must not be mixed with an older one.
        guard !usageFiles.contains(where: { files.fileExists(atPath: new.appendingPathComponent($0).path) }) else { return }
        for name in usageFiles where files.fileExists(atPath: old.appendingPathComponent(name).path) {
            try files.createDirectory(at: new, withIntermediateDirectories: true)
            try files.copyItem(at: old.appendingPathComponent(name), to: new.appendingPathComponent(name))
        }
    }
}
