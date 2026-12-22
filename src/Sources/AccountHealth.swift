import Foundation

/// Accounts whose login the provider has refused for good, so only signing in again helps.
/// Without this record they looked healthy and told the user to wait.
enum AccountHealth {
    static let changed = Notification.Name("VibeRouterAccountHealthChanged")

    private static let lock = NSLock()
    private static var entries: [String: String] = load()
    static var storeURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VibeRouter/account-health.json")

    /// `accountID` is the auth file name, the same value as `AuthAccount.id`.
    /// `reason` is shown to the user, so it must be a plain sentence without provider error codes.
    static func markNeedsSignIn(_ accountID: String, reason: String) { update { $0[accountID] = reason } }

    /// Call after a successful sign-in or renewal, and when the account is removed.
    static func clear(_ accountID: String) { update { $0[accountID] = nil } }

    /// Nil when the login works as far as we know.
    static func needsSignInReason(_ accountID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return entries[accountID]
    }

    private static func update(_ change: (inout [String: String]) -> Void) {
        lock.lock()
        let before = entries
        change(&entries)
        let after = entries
        if before != after {
            try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(after) { try? data.write(to: storeURL, options: .atomic) }
        }
        lock.unlock()
        guard before != after else { return }
        DispatchQueue.main.async { NotificationCenter.default.post(name: changed, object: nil) }
    }

    private static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: storeURL) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
