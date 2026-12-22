import Foundation

/// Writes for files that hold logins or belong to another app: owner-only from the first byte,
/// replaced in one step, and through a symbolic link rather than over it, because dotfile
/// managers keep the real file elsewhere.
enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        let target = target(of: url)
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            guard fm.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.write(contentsOf: data)
            // A renewed login exists nowhere else, so it must survive a power cut.
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, target.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    /// For folders that are only VibeRouter's. An older version may have created one open to everyone.
    static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func writeJSON(_ json: [String: Any], to url: URL) throws {
        try write(JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]), to: url)
    }

    /// Nil when there is no file. Throws when there is one that is not a JSON object, so a caller
    /// never mistakes a damaged file for an empty one and replaces it.
    static func readJSON(at url: URL) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Unreadable(path: url.path) }
        return json
    }

    struct Unreadable: LocalizedError {
        let path: String
        var errorDescription: String? {
            "\((path as NSString).abbreviatingWithTildeInPath) is damaged, so it was left as it is. Fix or remove that file, then try again."
        }
    }

    /// The file a symbolic link leads to, also when that file does not exist yet.
    static func target(of url: URL) -> URL {
        var current = url
        for _ in 0..<16 {
            guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else { break }
            current = URL(fileURLWithPath: link, relativeTo: current.deletingLastPathComponent()).absoluteURL
        }
        return current
    }
}

/// Copies of other apps' login files, kept only while a switch is under way.
final class LoginBackup {
    static let pathExtension = "viberouter-bak"
    private var saved: [(url: URL, original: Data?)] = []

    static func url(for file: URL) -> URL { file.appendingPathExtension(pathExtension) }

    /// Call before writing `url`.
    func keep(_ url: URL) throws {
        guard !saved.contains(where: { $0.url == url }) else { return }
        let original = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        if let original { try PrivateFile.write(original, to: Self.url(for: url)) }
        saved.append((url, original))
    }

    /// The switch worked: the previous login must not stay on disk.
    func discard() {
        for entry in saved { try? FileManager.default.removeItem(at: Self.url(for: entry.url)) }
        saved = []
    }

    func restore() {
        for entry in saved {
            if let original = entry.original { try? PrivateFile.write(original, to: entry.url) }
            else { try? FileManager.default.removeItem(at: entry.url) }
        }
        discard()
    }
}

/// The one way account code writes a saved login: it refuses to put one account's login in another's file.
enum AccountFile {
    static func write(_ payload: [String: Any], to file: URL) -> Bool {
        guard AccountCredentialIdentity.isConsistent(payload) else { return false }
        if let original = NativeUsageFetcher.readAuthPayload(at: file),
           AccountCredentialIdentity.hasConflict(original, payload) { return false }
        do {
            try PrivateFile.writeJSON(payload, to: file)
            return true
        } catch {
            NSLog("[AccountFile] Could not write %@: %@", file.lastPathComponent, error.localizedDescription)
            return false
        }
    }

    /// Write `updated` only while `file` still holds the tokens it had in `original`. A renewal or
    /// sign-in that landed in between holds a newer login, and writing over it would lose that.
    static func replace(_ original: [String: Any], with updated: [String: Any], at file: URL) -> Bool {
        AccountCredentialStore.locked(file.deletingLastPathComponent()) {
            guard let current = NativeUsageFetcher.readAuthPayload(at: file) else { return false }
            let before = AccountCredentialIdentity.flattened(original), now = AccountCredentialIdentity.flattened(current)
            for key in ["access_token", "refresh_token", TokenRefreshService.parkedRefreshTokenKey]
            where before[key] as? String != now[key] as? String { return false }
            var merged = updated
            // Pausing an account while this ran must stick.
            merged["disabled"] = current["disabled"] ?? updated["disabled"]
            return write(merged, to: file)
        } ?? false
    }
}
