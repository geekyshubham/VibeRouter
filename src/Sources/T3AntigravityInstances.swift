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
    static func sync(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let url = home.appendingPathComponent(".t3/userdata/settings.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updated = refreshedSettings(root: root, activeEmail: AntigravityCLIToken.currentSnapshot()?.email),
              let output = try? JSONSerialization.data(
                  withJSONObject: updated, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return }
        do { try output.write(to: url, options: .atomic) }
        catch { NSLog("[T3Antigravity] Could not update T3's settings: %@", error.localizedDescription) }
    }
}
