import Darwin
import Foundation

/// Bookkeeping that lets exactly one process renew a login.
///
/// Most providers replace the refresh token on every renewal and end the whole login when an old
/// one comes back. So a renewal holds a lock per account shared by the app and the `viberouter`
/// command, a token that was exchanged is never sent again, and the replacement is kept here
/// until it is safely in the account's own file.
enum AccountRenewal {
    /// Tests point this at a temporary folder.
    static var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VibeRouter/renewal")

    private static let lock = NSLock()
    private static var unsavedInMemory: [String: [String: Any]] = [:]
    /// Longer than any provider keeps an unused refresh token.
    private static let ledgerLifetime: TimeInterval = 90 * 24 * 3600
    static let receivedAtKey = "viberouter_received_at"

    // MARK: - One renewal at a time

    /// Nil when another process still holds the lock after `wait`.
    static func withLock<T>(_ accountKey: String, waitingUpTo wait: TimeInterval = 60,
                            _ body: () async -> T) async -> T? {
        let url = directory.appendingPathComponent("locks/\(AccountCredentialIdentity.digest(accountKey)).lock")
        let deadline = Date().addingTimeInterval(wait)
        var lease = ClaudeNativeSessionRefresh.acquireLease(at: url)
        while lease == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            lease = ClaudeNativeSessionRefresh.acquireLease(at: url)
        }
        guard let lease else { return nil }
        defer { ClaudeNativeSessionRefresh.releaseLease(lease) }
        return await body()
    }

    // MARK: - Exchanged tokens

    static func isConsumed(kind: String, token: String) -> Bool {
        withLedger { $0[id(kind, token)] != nil } ?? false
    }

    /// The provider will not accept `token` again. `replacement` is its answer, kept until `saved`.
    static func consume(kind: String, token: String, replacement: [String: Any]? = nil) {
        let id = id(kind, token)
        // Written first: once the token is marked as used, this is the only copy of the login.
        if let replacement {
            lock.lock(); unsavedInMemory[id] = replacement; lock.unlock()
            do { try PrivateFile.writeJSON(replacement, to: unsavedURL(id)) }
            catch { NSLog("[AccountRenewal] Could not store a renewed login; keeping it in memory: %@", error.localizedDescription) }
        }
        _ = withLedger { $0[id] = Date().timeIntervalSince1970 }
    }

    /// A renewed login that never reached its account file.
    static func unsaved(kind: String, token: String) -> [String: Any]? {
        let id = id(kind, token)
        lock.lock()
        let remembered = unsavedInMemory[id]
        lock.unlock()
        return remembered ?? (try? PrivateFile.readJSON(at: unsavedURL(id))) ?? nil
    }

    static func saved(kind: String, token: String) {
        let id = id(kind, token)
        lock.lock(); unsavedInMemory[id] = nil; lock.unlock()
        try? FileManager.default.removeItem(at: unsavedURL(id))
    }

    private static func id(_ kind: String, _ token: String) -> String {
        AccountCredentialIdentity.digest(kind + ":" + token.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func unsavedURL(_ id: String) -> URL { directory.appendingPathComponent("unsaved/\(id).json") }

    /// Only digests and dates are stored. Nil when the ledger could not be locked.
    private static func withLedger<T>(_ body: (inout [String: Double]) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent("ledger.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return nil }
        defer { flock(fd, LOCK_UN) }
        let url = directory.appendingPathComponent("used-tokens.json")
        var ledger = (try? JSONDecoder().decode([String: Double].self, from: Data(contentsOf: url))) ?? [:]
        let before = ledger
        let result = body(&ledger)
        if ledger != before {
            let oldest = Date().timeIntervalSince1970 - ledgerLifetime
            ledger = ledger.filter { $0.value > oldest }
            if let data = try? JSONEncoder().encode(ledger) { try? PrivateFile.write(data, to: url) }
        }
        return result
    }
}
