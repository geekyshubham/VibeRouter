import Foundation
import Yams

/// Give each bundled CLI OAuth attempt a private auth directory. Its filename
/// conventions cannot overwrite live credentials before account identity is known.
struct AuthLoginStaging {
    let rootDirectory: URL
    let authDirectory: URL
    let configURL: URL
    let targetDirectory: URL

    init(configPath: String, targetDirectory: URL) throws {
        let text = try String(contentsOfFile: configPath, encoding: .utf8)
        guard var config = try Yams.load(yaml: text) as? [String: Any] else {
            throw StagingError.invalidConfig
        }
        self.targetDirectory = targetDirectory
        rootDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("viberouter-login-\(UUID().uuidString)")
        authDirectory = rootDirectory.appendingPathComponent("auth")
        configURL = rootDirectory.appendingPathComponent("config.yaml")
        do {
            try FileManager.default.createDirectory(at: authDirectory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
            config["auth-dir"] = authDirectory.path
            try Yams.dump(object: config).write(to: configURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        } catch {
            try? FileManager.default.removeItem(at: rootDirectory)
            throw error
        }
    }

    /// - Parameter lookUp: Asks Anthropic whose login it is, when the sign-in did not record that.
    func importAccounts(lookUp: (String) -> [String: Any]? = { ClaudeAccountIdentity.fetchProfileBlocking(access: $0) }) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: authDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var saved: [URL] = []
        for file in files {
            guard var record = NativeUsageFetcher.readAuthPayload(at: file) else { throw StagingError.invalidCredentials }
            if (record["type"] as? String)?.lowercased() == "claude" { try identifyClaude(&record, lookUp: lookUp) }
            saved.append(try AccountCredentialStore.save(record, in: targetDirectory))
        }
        AuthAccountLifecycle.clearTombstonesForPresentCodexSeats(authDirectory: targetDirectory)
        return saved
    }

    /// One address can hold several Claude organisations. Without knowing which one signed in, the
    /// new login could replace another organisation's.
    private func identifyClaude(_ record: inout [String: Any], lookUp: (String) -> [String: Any]?) throws {
        if record[ClaudeAccountIdentity.oauthAccountKey] == nil, let access = AccountCredentialIdentity.access(record),
           let profile = lookUp(access), !AccountCredentialIdentity.hasConflict(record, profile) {
            ClaudeAccountIdentity.adoptDetails(from: profile, onto: &record)
        }
        let incoming = record
        let unnamed = ((try? FileManager.default.contentsOfDirectory(at: targetDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { file in NativeUsageFetcher.readAuthPayload(at: file).map { (file, $0) } }
            .filter { AccountCredentialIdentity.provider($0.1) == "claude" && ClaudeAccountIdentity.organization($0.1) == nil
                && AccountCredentialIdentity.mayBeSameAccount($0.1, incoming) }
        for (file, stored) in unnamed {
            // A login that has ended is what this sign-in replaces.
            guard AccountHealth.needsSignInReason(file.lastPathComponent) != nil else {
                guard ClaudeAccountIdentity.organization(incoming) != nil else { throw StagingError.unknownAccount }
                continue
            }
            var named = stored
            ClaudeAccountIdentity.adoptDetails(from: incoming, onto: &named)
            _ = AccountFile.replace(stored, with: named, at: file)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: rootDirectory) }

    enum StagingError: LocalizedError {
        case invalidConfig, invalidCredentials, unknownAccount
        var errorDescription: String? {
            switch self {
            case .invalidConfig: return "Could not prepare the OAuth login configuration."
            case .unknownAccount: return "Could not look up this account with Anthropic. Check your connection, then sign in again."
            case .invalidCredentials: return "The login did not save valid account credentials."
            }
        }
    }
}
