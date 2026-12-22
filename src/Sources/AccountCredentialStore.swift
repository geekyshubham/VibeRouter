import Darwin
import Foundation

/// Every onboarding path saves through this store, including the bundled OAuth
/// binary. Re-authentication may update a verified match; another login gets its
/// own file regardless of the filename or label supplied by the source app.
enum AccountCredentialStore {
    private static let lock = NSLock()

    @discardableResult
    static func save(_ record: [String: Any], in directory: URL, overwrite: Bool = true) throws -> URL {
        guard AccountCredentialIdentity.provider(record) != nil,
              AccountCredentialIdentity.isConsistent(record) else {
            throw StoreError.invalidIdentity
        }
        let flat = AccountCredentialIdentity.flattened(record)
        guard AccountCredentialIdentity.access(flat) != nil
            || AccountCredentialIdentity.value(flat, ["api_key", "apiKey", "refresh_token", "refreshToken"]) != nil else {
            throw StoreError.missingCredentials
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let result = locked(directory, { Result { try saveLocked(record, in: directory, overwrite: overwrite) } })
        else { throw StoreError.lockFailed }
        return try result.get()
    }

    /// Serialize the app and CLI too, so concurrent imports cannot both create a file and a
    /// change never lands on top of a newer one. `body` must not call back into this store.
    static func locked<T>(_ directory: URL, _ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        let fd = open(directory.appendingPathComponent(".viberouter-accounts.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return nil }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    private static func saveLocked(_ record: [String: Any], in directory: URL, overwrite: Bool) throws -> URL {
        let flat = AccountCredentialIdentity.flattened(record)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let canonical = directory.appendingPathComponent(AccountCredentialIdentity.filename(record))
        let matches = files.filter { file in
            guard let stored = NativeUsageFetcher.readAuthPayload(at: file),
                  AccountCredentialIdentity.provider(stored) == AccountCredentialIdentity.provider(record) else { return false }
            return AccountCredentialIdentity.sameAccount(stored, record)
        }
        // A sparse login may match multiple real workspaces. Never choose one
        // arbitrarily or use the sparse record to merge conflicting members.
        let matchedRecords = matches.compactMap { NativeUsageFetcher.readAuthPayload(at: $0) }
        for (index, candidate) in matchedRecords.enumerated() {
            guard !matchedRecords.dropFirst(index + 1).contains(where: {
                AccountCredentialIdentity.hasConflict(candidate, $0)
            }) else { throw StoreError.ambiguousIdentity }
        }
        var destination = matches.first(where: { $0 == canonical }) ?? matches.first ?? canonical
        if !overwrite, !matches.isEmpty { throw StoreError.alreadyExists }
        // Even an unexpected filename collision must never overwrite another account.
        while FileManager.default.fileExists(atPath: destination.path) && !matches.contains(destination) {
            let prefix = (record["type"] as? String ?? "account").replacingOccurrences(of: "/", with: "_")
            destination = directory.appendingPathComponent("\(prefix)-account-\(UUID().uuidString).json")
        }
        var output = NativeUsageFetcher.readAuthPayload(at: destination) ?? [:]
        let existingKey = output["viberouter_account_key"] as? String
        output.merge(record) { _, incoming in incoming }
        var incomingIdentity = record
        incomingIdentity.removeValue(forKey: "viberouter_account_key")
        output["viberouter_account_key"] = existingKey ?? AccountCredentialIdentity.key(incomingIdentity)
        guard AccountCredentialIdentity.isConsistent(output) else { throw StoreError.invalidIdentity }
        if AccountCredentialIdentity.value(flat, ["refresh_token", "refreshToken", TokenRefreshService.parkedRefreshTokenKey]) != nil {
            // The old login's leftovers must not outlive it: a token kept aside while Claude Code
            // used the account, or the moment another token was received.
            for key in [TokenRefreshService.parkedRefreshTokenKey, AccountRenewal.receivedAtKey] where record[key] == nil {
                output[key] = nil
            }
        }
        try PrivateFile.writeJSON(output, to: destination)
        // Re-authentication owns one file. Remove verified stale copies only
        // after the replacement has been written successfully.
        for duplicate in matches where duplicate != destination {
            guard let stored = NativeUsageFetcher.readAuthPayload(at: duplicate),
                  AccountCredentialIdentity.sameAccount(stored, output) else { continue }
            try FileManager.default.removeItem(at: duplicate)
            AccountHealth.clear(duplicate.lastPathComponent)
        }
        AccountHealth.clear(destination.lastPathComponent)
        return destination.standardizedFileURL
    }

    enum StoreError: LocalizedError {
        case invalidIdentity, alreadyExists, missingCredentials, ambiguousIdentity, lockFailed
        var errorDescription: String? {
            switch self {
            case .invalidIdentity: return "Account identity does not match its credentials. Import this login's own credentials."
            case .alreadyExists: return "This account is already imported."
            case .ambiguousIdentity: return "This login matches multiple workspaces. Include its workspace or organisation ID to update the correct account."
            case .lockFailed: return "Could not lock the account store. Try adding this account again."
            case .missingCredentials: return "The login did not provide account credentials."
            }
        }
    }
}
