import Foundation

/// The key tools use to call this install's proxy. It is random per Mac user, so another account
/// or app on the machine cannot spend the user's plans just by knowing the port.
enum LocalAPIKey {
    /// The key every install used to share. It is in the public source, so it protects nothing.
    static let legacyShared = "viberouter"

    static let current: String = load(in: directory)

    /// Tools set up by an older version, and scripts the user wrote, still send the shared key.
    /// Upgraded installs keep accepting it until the user turns this off; new installs never do.
    static var acceptsLegacyShared: Bool {
        get { FileManager.default.fileExists(atPath: legacyMarker.path) }
        set {
            if newValue {
                FileManager.default.createFile(atPath: legacyMarker.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            } else {
                try? FileManager.default.removeItem(at: legacyMarker)
            }
        }
    }

    /// Creates the key at launch, so tools can be connected right away.
    static func prepare() { _ = current }

    /// Creating the key also decides about the shared one. The `viberouter` command can be the first
    /// to need the key, and an upgraded install must keep its tools working then too.
    static func load(in directory: URL) -> String {
        let keyFile = directory.appendingPathComponent("local-api-key.txt")
        let isUpgrade = FileManager.default.fileExists(atPath: directory.appendingPathComponent("merged-config.yaml").path)
        let isFirstUse = !FileManager.default.fileExists(atPath: keyFile.path)
        if isUpgrade && isFirstUse {
            FileManager.default.createFile(atPath: marker(in: directory).path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        return SecretFile.loadOrCreate(at: keyFile, prefix: "vr-")
    }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cli-proxy-api", isDirectory: true)
    }

    private static var legacyMarker: URL { marker(in: directory) }
    private static func marker(in directory: URL) -> URL { directory.appendingPathComponent(".accept-shared-key") }
}

/// A random secret kept in an owner-only file, shared by the app and the `viberouter` command.
enum SecretFile {
    static func loadOrCreate(at url: URL, prefix: String = "") -> String {
        if let stored = stored(at: url) { return stored }
        let key = prefix + (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        for _ in 0..<2 {
            // O_EXCL so the app and the CLI starting together agree on one key.
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 {
                let data = Array((key + "\n").utf8)
                let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                close(fd)
                if written != data.count { try? FileManager.default.removeItem(at: url) }
                return key
            }
            if let stored = stored(at: url) { return stored }
            try? FileManager.default.removeItem(at: url)
        }
        NSLog("[SecretFile] Could not save %@; using it for this session only", url.lastPathComponent)
        return key
    }

    private static func stored(at url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.count >= 32 ? key : nil
    }
}
