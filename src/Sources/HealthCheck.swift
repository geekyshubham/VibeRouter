import Foundation

/// What `viberouter doctor` prints and the diagnostics export contains.
struct HealthCheck: Equatable {
    let name: String
    let isOK: Bool
    let detail: String

    struct Context {
        var directory = LocalAPIKey.directory
        var clientPort = ProxyPorts.client
        var backendPort = ProxyPorts.backend
        var accessKey = LocalAPIKey.current
        var appIsRunning = true
        var needsSignIn: (String) -> String? = AccountHealth.needsSignInReason
        var findHolder: (Int) -> PortHolder? = PortHolder.find
    }

    static func run(_ context: Context = Context()) async -> [HealthCheck] {
        async let proxy = serverCheck(
            "proxy", port: context.clientPort, path: "/v1/models", key: context.accessKey, context,
            refused: "Port \(context.clientPort) answers, but not to this VibeRouter's key."
        )
        async let backend = serverCheck("backend", port: context.backendPort, path: "/healthz", key: nil, context,
                                        refused: "Port \(context.backendPort) answers, but not as VibeRouter's server.")
        let app = HealthCheck(name: "menu_bar_app", isOK: context.appIsRunning,
                              detail: context.appIsRunning ? "running" : "Not running. Open VibeRouter.")
        return await [app, proxy, backend] + fileChecks(context) + accountChecks(context)
    }

    private static func serverCheck(
        _ name: String, port: Int, path: String, key: String?, _ context: Context, refused: String
    ) async -> HealthCheck {
        // The first model list can wait for kiro-cli.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 15)
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let status = (try? await AppHTTP.session.data(for: request)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
        if status == 200 { return HealthCheck(name: name, isOK: true, detail: "answers on port \(port)") }
        guard PortHolder.isInUse(port) else {
            return HealthCheck(name: name, isOK: false, detail: "Nothing answers on port \(port). Start VibeRouter's server.")
        }
        let holder = context.findHolder(port)
        let ours = ["VibeRouter", "cli-proxy-api-plus"].contains(holder?.name ?? "")
        return HealthCheck(name: name, isOK: false, detail: ours ? refused : PortHolder.message(port: port, holder: holder))
    }

    private static func fileChecks(_ context: Context) -> [HealthCheck] {
        let folder = context.directory
        var checks = [permissionCheck("settings_folder", folder, allowed: 0o700)]
        for name in ["local-api-key.txt", "management-key.txt", "merged-config.yaml"] {
            checks.append(permissionCheck(name, folder.appendingPathComponent(name), allowed: 0o600))
        }
        for name in ["config.yaml", "merged-config.yaml", ConsoleSettings.overlayFilename] {
            let file = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            let isReadable = ConsoleSettings.load(file) != nil
            checks.append(HealthCheck(name: "\(name)_format", isOK: isReadable,
                                      detail: isReadable ? "valid" : "\(file.path) is not valid YAML. Correct it, then start VibeRouter again."))
        }
        return checks
    }

    private static func permissionCheck(_ name: String, _ file: URL, allowed: Int) -> HealthCheck {
        guard let mode = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int else {
            return HealthCheck(name: name, isOK: false, detail: "\(file.path) is missing. Start VibeRouter to create it.")
        }
        guard mode & ~allowed & 0o777 == 0 else {
            return HealthCheck(name: name, isOK: false,
                               detail: "Other users of this Mac can open \(file.path). Start VibeRouter again to close it.")
        }
        return HealthCheck(name: name, isOK: true, detail: "only you can open it")
    }

    private static func accountChecks(_ context: Context) -> [HealthCheck] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: context.directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .filter { file in
                guard let data = try? Data(contentsOf: file), let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return fields["type"] is String
            }
            .map(\.lastPathComponent).sorted()
        let waiting = files.compactMap { name in context.needsSignIn(name).map { "\(name): \($0)" } }
        return [
            HealthCheck(name: "accounts", isOK: !files.isEmpty,
                        detail: files.isEmpty ? "No accounts yet. Add one in VibeRouter's settings." : "\(files.count) found"),
            HealthCheck(name: "sign_ins", isOK: waiting.isEmpty,
                        detail: waiting.isEmpty ? "no account needs a new sign-in" : "Sign in again: " + waiting.joined(separator: "; ")),
        ]
    }

    /// App version, macOS and processor.
    static var systemDescription: String {
        let info = Bundle.main.infoDictionary ?? [:]
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return """
        VibeRouter \(info["CFBundleShortVersionString"] as? String ?? "development") (\(info["CFBundleVersion"] as? String ?? "-"))
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        \(machine)
        """
    }
}
