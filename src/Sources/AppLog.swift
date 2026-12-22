import Foundation
import os

/// Every log line in the app, in a file a customer can send us and in Console.
/// Email addresses and anything that looks like a credential are removed before writing.
enum AppLog {
    static let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/VibeRouter", isDirectory: true)
    static var file: URL { folder.appendingPathComponent("viberouter.log") }

    private static let maxBytes: UInt64 = 5 * 1024 * 1024
    private static let queue = DispatchQueue(label: "com.viberouter.log", qos: .utility)
    private static let logger = Logger(subsystem: "com.viberouter.app", category: "app")

    static func write(_ message: String) {
        let line = redact(message)
        logger.notice("\(line, privacy: .public)")
        queue.async { append(Date().ISO8601Format() + " " + line + "\n") }
    }

    /// Waits for queued lines, for use before exporting diagnostics.
    static func flush() { queue.sync {} }

    static func redact(_ text: String) -> String {
        patterns.reduce(text) { partial, rule in
            rule.regex.stringByReplacingMatches(
                in: partial, range: NSRange(partial.startIndex..., in: partial), withTemplate: rule.template
            )
        }
    }

    private static let patterns: [(regex: NSRegularExpression, template: String)] = [
        (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#, "$1 <redacted>"),
        (#"(?i)((?:access|refresh|id)_?token|api[_-]?key|client_secret|secret|password)(\\?["']?\s*[=:]\s*\\?["']?)(?:\\[^"'\s]|[^\s"'\\&,;}]){6,}"#, "$1$2<redacted>"),
        (#"(?i)([?&](?:key|token|auth|auth_token|sig|signature)=)[^\s"'&]+"#, "$1<redacted>"),
        (#"\bAIza[A-Za-z0-9_-]{20,}"#, "<redacted>"),
        (#"(?i)\b(code|state|ticket)=[^\s"'&]{8,}"#, "$1=<redacted>"),
        (#"\b(?:sk|vr|oc_sk|xpl|gho|ghp|ya29|xai)[-_.][A-Za-z0-9._-]{12,}"#, "<redacted>"),
        (#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+\.?[A-Za-z0-9_-]*"#, "<redacted>"),
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<email>"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static func append(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? UInt64, size > maxBytes {
            let previous = folder.appendingPathComponent("viberouter.1.log")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: file, to: previous)
        }
        if !fm.fileExists(atPath: file.path) {
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}

/// Takes the place of Foundation's `NSLog` in this module. That one shows up as `<private>` in
/// Console on a customer's Mac and is not saved anywhere.
func NSLog(_ format: String, _ arguments: CVarArg...) {
    AppLog.write(arguments.isEmpty ? format : String(format: format, arguments: arguments))
}
