import Foundation
import Yams

/// Decides whether a request may use the local proxy at all. Being on loopback is not enough:
/// a web page can make the browser send requests here, and DNS rebinding can make a hostile
/// site look same-origin. Browsers always put the site in `Host` or `Origin`, so both must be local.
enum LocalRequestGuard {
    /// Why the request is refused, or nil when it is allowed.
    static func refusal(headers: [(String, String)]) -> String? {
        for (name, value) in headers {
            switch name.lowercased() {
            case "host" where !isLoopback(hostPort: value):
                return "VibeRouter only answers requests addressed to localhost."
            case "origin" where !isAllowedOrigin(value):
                return "VibeRouter does not accept requests from web pages."
            default:
                continue
            }
        }
        return nil
    }

    /// Literal loopback names only. Nothing is resolved, because an attacker controls their own DNS.
    static func isLoopback(hostPort: String) -> Bool {
        var host = hostPort.trimmingCharacters(in: .whitespaces).lowercased()
        if host.hasPrefix("[") {
            guard let end = host.firstIndex(of: "]") else { return false }
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if host.filter({ $0 == ":" }).count == 1 {
            host = String(host.prefix { $0 != ":" })
        }
        if host == "localhost" || host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets[0] == "127" && octets.allSatisfy { UInt8($0) != nil }
    }

    /// Local pages, and desktop apps whose windows use their own scheme (such as `vscode-webview://`).
    static func isAllowedOrigin(_ origin: String) -> Bool {
        let parts = origin.trimmingCharacters(in: .whitespaces).components(separatedBy: "://")
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        guard ["http", "https"].contains(parts[0].lowercased()) else { return true }
        return isLoopback(hostPort: parts[1])
    }
}

/// Where a request to the client port goes. Anything not listed is refused: an unknown path used to
/// be sent to ampcode.com with the prompt and key in it.
enum ProxyRoute: Equatable {
    case backend(String)
    case amp(String)
    /// The console lives on the backend port and is never relayed.
    case console
    case management
    case unknown

    private static let backendPrefixes = ["/v1/", "/api/v1/", "/api/provider/", "/v1beta/", "/backend-api/codex/"]
    /// API paths sent without `/v1`, which happens when a tool's base URL leaves it out.
    private static let bareAPIPaths: Set<String> = [
        "/messages", "/messages/count_tokens", "/chat/completions", "/completions",
        "/responses", "/responses/compact", "/models",
    ]
    private static let ampPrefixes = ["/api/", "/auth", "/threads", "/docs", "/settings", "/news.rss"]

    static func route(_ target: String, ampEnabled: Bool) -> ProxyRoute {
        let path = String(target.prefix { $0 != "?" })
        if path.hasPrefix("/provider/") { return .backend("/api" + target) }
        if path == "/management.html" { return .console }
        if path.hasPrefix("/v0/") || path.hasPrefix("/management") { return .management }
        if path == "/healthz" || path.hasPrefix("/v1internal:") || backendPrefixes.contains(where: path.hasPrefix) {
            return .backend(target)
        }
        if bareAPIPaths.contains(path) { return .backend("/v1" + target) }
        if ampEnabled, ampPrefixes.contains(where: path.hasPrefix) { return .amp(target) }
        return .unknown
    }

    /// Amp's traffic is relayed only for people who pointed Amp at VibeRouter themselves.
    static func ampPointsHere(
        port: UInt16,
        settings: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/amp/settings.json")
    ) -> Bool {
        guard let data = try? Data(contentsOf: settings),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = root["amp.url"] as? String, let url = URL(string: value), let host = url.host
        else { return false }
        return LocalRequestGuard.isLoopback(hostPort: host) && url.port == Int(port)
    }
}

/// Which keys may use the proxy. Checked once per request, before it reaches any provider.
struct CallerAccess {
    var localKey: () -> String = { LocalAPIKey.current }
    var acceptsShared: () -> Bool = { LocalAPIKey.acceptsLegacyShared }
    /// Access keys the user added in the console.
    var userKeys: () -> [String] = RuntimeAccessKeys.shared.current

    static let refusal = "This tool does not have a valid VibeRouter key. Open VibeRouter's settings and connect the tool again."

    static func presentedKeys(_ headers: [(String, String)]) -> [String] {
        headers.compactMap { name, value in
            switch name.lowercased() {
            case "authorization":
                let parts = value.split(separator: " ", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
                return parts[1].trimmingCharacters(in: .whitespaces)
            case "x-api-key", "x-goog-api-key":
                return value
            default:
                return nil
            }
        }.filter { !$0.isEmpty }
    }

    func allows(_ headers: [(String, String)]) -> Bool {
        let presented = Self.presentedKeys(headers)
        guard !presented.isEmpty else { return false }
        if presented.contains(where: { Self.matches($0, localKey()) }) { return true }
        let sharedAllowed = acceptsShared()
        if sharedAllowed, presented.contains(LocalAPIKey.legacyShared) { return true }
        // The shared key can still be listed in a config written before the user turned it off.
        return userKeys().contains { key in
            key != LocalAPIKey.legacyShared && !key.isEmpty && presented.contains { Self.matches($0, key) }
        }
    }

    /// The keys VibeRouter itself issued, which must never be sent on to another company. An Amp key
    /// added as an access key is still Amp's own, and ampcode.com needs it.
    func isOwnKey(_ key: String) -> Bool {
        !key.hasPrefix("sgamp_") && (key == localKey() || key == LocalAPIKey.legacyShared || userKeys().contains(key))
    }

    /// Takes the same time wherever the first difference is.
    private static func matches(_ a: String, _ b: String) -> Bool {
        let (left, right) = (Array(a.utf8), Array(b.utf8))
        guard left.count == right.count, !left.isEmpty else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The `api-keys` of the running configuration, read again only when the file changes.
final class RuntimeAccessKeys {
    static let shared = RuntimeAccessKeys(file: LocalAPIKey.directory.appendingPathComponent("merged-config.yaml"))

    private let file: URL
    private let lock = NSLock()
    private var stamp = ""
    private var keys: [String] = []

    init(file: URL) { self.file = file }

    func current() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return keys }
        let now = "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(attributes[.size] ?? "")|\(attributes[.systemFileNumber] ?? "")"
        guard now != stamp else { return keys }
        // The backend empties the file for a moment while saving. Keep the old keys until it is whole again.
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let root = (try? Yams.load(yaml: text)).flatMap(ConfigComposer.stringKeyedDictionary), root["auth-dir"] != nil else { return keys }
        stamp = now
        keys = ConfigComposer.stringArray(root["api-keys"])
        return keys
    }
}
