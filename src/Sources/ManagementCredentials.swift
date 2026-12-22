import Foundation

/// The two local ports, for the app and the `viberouter` command alike.
enum ProxyPorts {
    static let clientKey = "clientPort"
    static let defaultClient = 8317
    static let backend = 8318

    /// The port tools connect to. The user can change it when another program needs 8317.
    static var client: Int { usable(UserDefaults.standard.integer(forKey: clientKey)) }

    /// `stored`, or the default when nothing usable is stored.
    static func usable(_ stored: Int) -> Int { isValidClient(stored) ? stored : defaultClient }

    /// Ports below 1024 need an administrator.
    static func isValidClient(_ port: Int) -> Bool {
        (1024...65_535).contains(port) && port != backend
    }
}

/// Credentials for the CLIProxyAPI Management UI (`/management.html`).
///
/// CLIProxyAPI disables all `/v0/management/*` routes when `remote-management.secret-key`
/// is empty (HTTP 404: "Management API not found").
enum ManagementCredentials {
    /// The globally-known default key shipped in this (public) repo. A network-
    /// exposed management API must never be protected by only this value.
    static let defaultSecretKey = "viberouter-admin"

    /// Per-user management key injected into merged-config.yaml, shared by the app and the CLI.
    /// Enter this in the management.html login field (Authorization: Bearer …).
    static let secretKey = SecretFile.loadOrCreate(at: secretKeyFileURL)

    static var secretKeyFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cli-proxy-api")
            .appendingPathComponent("management-key.txt")
    }

    /// Backend that serves management.html and /v0/management/* (CLIProxyAPI process).
    static let backendPort = ProxyPorts.backend

    static var managementHTMLURL: URL {
        URL(string: "http://127.0.0.1:\(backendPort)/management.html")!
    }

    static var backendBaseURL: String {
        "http://127.0.0.1:\(backendPort)"
    }
}
