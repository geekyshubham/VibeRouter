import Foundation
import Combine
import AppKit
import Yams

/// The backend process, and the configuration it runs with.
class ServerManager: ObservableObject {
    /// Only used on `processQueue`, where starting and stopping wait for each other.
    private var process: Process?
    /// Only used on `authQueue`.
    private var activeAuthProcess: Process?
    /// True once the backend answers.
    @Published private(set) var isRunning = false
    /// The backend ended without being asked to.
    var onUnexpectedStop: (() -> Void)?
    @Published private(set) var customProviders: [CustomProviderDefinition] = []
    @Published private(set) var customProviderCredentials: [String: [CustomProviderCredential]] = [:]
    @Published private(set) var configErrorMessage: String?

    /// Provider enabled states - when disabled, models are excluded via oauth-excluded-models
    @Published var enabledProviders: [String: Bool] = [:] {
        didSet {
            guard enabledProviders != oldValue else { return }
            UserDefaults.standard.set(enabledProviders, forKey: "enabledProviders")
        }
    }

    /// Vercel AI Gateway configuration for Claude requests
    @Published var vercelGatewayEnabled: Bool = false {
        didSet {
            guard vercelGatewayEnabled != oldValue else { return }
            UserDefaults.standard.set(vercelGatewayEnabled, forKey: "vercelGatewayEnabled")
            onVercelConfigChanged?()
        }
    }
    @Published var vercelApiKey: String = "" {
        didSet {
            guard vercelApiKey != oldValue else { return }
            UserDefaults.standard.set(vercelApiKey, forKey: "vercelApiKey")
            onVercelConfigChanged?()
        }
    }
    var onVercelConfigChanged: (() -> Void)?

    /// Helper class to capture output text across closures
    private class OutputCapture {
        private let lock = NSLock()
        private var storage = ""
        var text: String {
            get { lock.lock(); defer { lock.unlock() }; return storage }
            set { lock.lock(); defer { lock.unlock() }; storage = newValue }
        }
        func append(_ chunk: String) {
            lock.lock()
            storage += chunk
            lock.unlock()
        }
    }
    private let processQueue = DispatchQueue(label: "com.viberouter.server-process", qos: .userInitiated)
    private let authQueue = DispatchQueue(label: "com.viberouter.auth-process", qos: .userInitiated)
    private let stopRequests = StopCounter()
    private let credentialMutationQueue = DispatchQueue(label: "com.viberouter.credential-mutations", qos: .userInitiated)
    private let configInputStateQueue = DispatchQueue(label: "com.viberouter.config-input-state", qos: .userInitiated)
    private let configResolutionQueue = DispatchQueue(label: "com.viberouter.config-resolution", qos: .userInitiated)
    private lazy var zaiAPIKeyStore = ZAIAPIKeyStore(directoryURL: directory)
    private lazy var customProviderCredentialStore = CustomProviderCredentialStore(directoryURL: directory)
    private lazy var configStore = RuntimeConfigStore(directory: directory)
    private var isResolvingConfigUpdate = false
    private var hasPendingConfigUpdate = false
    private var observedConfigInputsFingerprint = ""
    private var isDiscoveringModels = false
    private var pendingModelDiscovery: Bool?
    private var modelDiscoveryTimer: Timer?

    private enum Timing {
        /// Longest wait for the backend's first answer. A Mac that just booted can be slow.
        /// The backend finishes renewals that are under way, for up to 20 seconds. Ending it sooner can
        /// lose a login whose old token has already been replaced.
        static let backendStopGrace: TimeInterval = 22
        static let readinessTimeout: TimeInterval = 30
        /// Delay before sending newline to accept Gemini's default project choice
        static let geminiDefaultProjectAcceptDelay: TimeInterval = 3.0
        /// Delay before sending newline to keep Codex login waiting for browser callback
        static let codexCallbackKeepaliveDelay: TimeInterval = 12.0
    }
    
    private enum CustomProviderConstants {
        static let userConfigFilename = "config.yaml"
    }

    private struct LoadedBaseConfig {
        let root: [String: Any]
        /// What the console changed, already part of `root`.
        var overlay: [String: Any] = [:]
    }

    private struct ConfigResolutionFailure: Error {
        let message: String
    }

    private struct CustomProviderCredentialKey: Hashable {
        let providerID: String
        let apiKey: String
    }
    
    /// Counts requests to stop, so a start that is still waiting for the backend can give up.
    private final class StopCounter {
        private let lock = NSLock()
        private var count = 0
        var current: Int { lock.lock(); defer { lock.unlock() }; return count }
        func add() { lock.lock(); defer { lock.unlock() }; count += 1 }
    }

    private let directory: URL
    private let resources: URL?
    private let backendPort: Int

    /// `resources` holds the backend program and the bundled `config.yaml`, which names `backendPort`.
    init(directory: URL = LocalAPIKey.directory, resources: URL? = Bundle.main.resourceURL, backendPort: Int = ProxyPorts.backend) {
        self.directory = directory
        self.resources = resources
        self.backendPort = backendPort
        if let saved = UserDefaults.standard.dictionary(forKey: "enabledProviders") as? [String: Bool] {
            enabledProviders = saved
        }
        vercelGatewayEnabled = UserDefaults.standard.bool(forKey: "vercelGatewayEnabled")
        vercelApiKey = UserDefaults.standard.string(forKey: "vercelApiKey") ?? ""
        reloadCustomProviders()
        markObservedConfigInputsCurrent()
    }

    /// Check if a provider is enabled (defaults to true if not set)
    func isProviderEnabled(_ providerKey: String) -> Bool {
        isProviderEnabled(providerKey, baseConfigRoot: nil, enabledProviderStates: enabledProviders)
    }

    private func isProviderEnabled(_ providerKey: String, baseConfigRoot: [String: Any]?) -> Bool {
        isProviderEnabled(providerKey, baseConfigRoot: baseConfigRoot, enabledProviderStates: enabledProviders)
    }

    private func isProviderEnabled(
        _ providerKey: String,
        baseConfigRoot: [String: Any]?,
        enabledProviderStates: [String: Bool]
    ) -> Bool {
        let userEnabled = enabledProviderStates[providerKey] ?? true
        guard userEnabled else {
            return false
        }
        return providerConfigLockReason(providerKey, baseConfigRoot: baseConfigRoot) == nil
    }

    func providerConfigLockReason(_ providerKey: String) -> String? {
        providerConfigLockReason(providerKey, baseConfigRoot: nil)
    }

    private func providerConfigLockReason(_ providerKey: String, baseConfigRoot: [String: Any]?) -> String? {
        guard let oauthProviderKey = ProviderCatalog.oauthProviderKeys[providerKey] else {
            return nil
        }
        let root: [String: Any]
        if let baseConfigRoot {
            root = baseConfigRoot
        } else {
            guard case .success(let baseConfig) = loadBaseConfigRoot() else {
                return nil
            }
            root = baseConfig.root
        }
        guard ConfigComposer.isOAuthProviderWildcardExcluded(oauthProviderKey, in: root) else {
            return nil
        }
        return "Disabled in config via oauth-excluded-models. Remove the '*' exclusion for \(oauthProviderKey) to enable it here."
    }

    func isProviderToggleLocked(_ providerKey: String) -> Bool {
        providerConfigLockReason(providerKey) != nil
    }

    /// Set provider enabled state and regenerate config (hot reload - no restart needed)
    func setProviderEnabled(_ providerKey: String, enabled: Bool) {
        enabledProviders[providerKey] = enabled
        if enabled, let lockReason = providerConfigLockReason(providerKey) {
            addLog("⚠️ \(providerKey) remains disabled: \(lockReason)")
        } else {
            addLog(enabled ? "✓ Enabled provider: \(providerKey)" : "⚠️ Disabled provider: \(providerKey)")
        }
        reloadCustomProviders()
        requestConfigUpdate()
    }
    
    private static func refreshHarnessModelPickersWhenReady(attempt: Int = 0) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (attempt == 0 ? 1 : 3)) {
            if !CLIHarnessAutoconfigure.refreshManagedModelPickers(), attempt < 10 {
                refreshHarnessModelPickersWhenReady(attempt: attempt + 1)
            }
        }
    }

    func start(completion: @escaping (Bool) -> Void) {
        launch { result in completion((try? result.get()) != nil) }
    }

    /// Starts the backend and reports on the main queue once it answers, or why it does not.
    func launch(completion: @escaping (Result<Void, ServerStartError>) -> Void) {
        let states = enabledProviders, stopCount = stopRequests.current
        processQueue.async { [self] in
            if let process, process.isRunning {
                DispatchQueue.main.async { completion(.success(())) }
                return
            }
            let result = Result { try startProcess(enabledProviderStates: states, stopCount: stopCount) }
                .mapError { $0 as? ServerStartError ?? .failed($0.localizedDescription) }
            DispatchQueue.main.async { [self] in
                switch result {
                case .success(let process) where process.isRunning:
                    isRunning = true
                    NSLog("[Server] Running on port %d", backendPort)
                    NotificationCenter.default.post(name: .serverStatusChanged, object: nil)
                    Self.refreshHarnessModelPickersWhenReady()
                    startModelDiscovery()
                    completion(.success(()))
                case .success:
                    completion(.failure(Self.stoppedDuringStart))
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    private static let stoppedDuringStart = ServerStartError.failed(
        "VibeRouter's server stopped while it was starting. Start it again. If that does not help, export diagnostics and send them to support."
    )

    private func startProcess(enabledProviderStates: [String: Bool], stopCount: Int) throws -> Process {
        guard let executable = backendExecutable else {
            throw ServerStartError.failed("Part of VibeRouter is missing. Install it again.")
        }
        LocalProcess.stopLeftover(recordedIn: backendPIDFile, executable: executable)
        // Older versions did not record the process.
        if PortHolder.isInUse(backendPort) {
            guard let holder = PortHolder.find(port: backendPort),
                  LocalProcess.stopLeftover(holder.pid, executable: executable) else {
                throw ServerStartError.portInUse(backendPort)
            }
        }
        let configPath = try currentConfigPath(enabledProviderStates: enabledProviderStates)

        let process = Process()
        process.executableURL = executable
        process.arguments = ["-config", configPath]
        // The console shows this address, and its Playground sends requests there.
        process.environment = ProcessInfo.processInfo.environment.merging(["VIBEROUTER_CLIENT_PORT": "\(ProxyPorts.client)"]) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        LineLogger { NSLog("[backend] %@", $0) }.attach(to: output)
        process.terminationHandler = { [weak self] process in
            NSLog("[Server] The backend ended with code %d", process.terminationStatus)
            DispatchQueue.main.async { self?.processEnded(process) }
        }
        do { try process.run() } catch {
            throw ServerStartError.failed("VibeRouter could not start its server: \(error.localizedDescription)")
        }
        LocalProcess.save(process.processIdentifier, to: backendPIDFile)
        self.process = process

        let health = URL(string: "http://127.0.0.1:\(backendPort)/healthz")!
        LocalProcess.wait(upTo: Timing.readinessTimeout) {
            !process.isRunning || stopRequests.current != stopCount || Self.answers(health)
        }
        guard process.isRunning, stopRequests.current == stopCount else {
            stopProcess()
            throw Self.stoppedDuringStart
        }
        guard Self.answers(health) else {
            stopProcess()
            throw ServerStartError.failed("VibeRouter's server did not answer within \(Int(Timing.readinessTimeout)) seconds. Start it again.")
        }
        return process
    }

    private static func answers(_ url: URL) -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = "HEAD"
        let done = DispatchSemaphore(value: 0)
        var status = 0
        AppHTTP.session.dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        done.wait()
        return status == 200
    }

    private func processEnded(_ ended: Process) {
        guard isRunning else { return }
        processQueue.async { [self] in
            // `stopProcess` clears it first, so a process that is still here ended by itself.
            guard process === ended else { return }
            process = nil
            try? FileManager.default.removeItem(at: backendPIDFile)
            DispatchQueue.main.async { [self] in
                isRunning = false
                NotificationCenter.default.post(name: .serverStatusChanged, object: nil)
                onUnexpectedStop?()
            }
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        stopRequests.add()
        processQueue.async { [self] in
            stopProcess()
            DispatchQueue.main.async { [self] in
                isRunning = false
                NotificationCenter.default.post(name: .serverStatusChanged, object: nil)
                completion?()
            }
        }
    }

    private func stopProcess() {
        guard let process else { return }
        self.process = nil
        if process.isRunning { LocalProcess.stop(process.processIdentifier, grace: Timing.backendStopGrace) { process.isRunning } }
        try? FileManager.default.removeItem(at: backendPIDFile)
    }

    private var backendExecutable: URL? {
        guard let url = resources?.appendingPathComponent("cli-proxy-api-plus"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private var backendPIDFile: URL { directory.appendingPathComponent("backend.pid") }
    private var loginPIDFile: URL { directory.appendingPathComponent("login.pid") }

    /// With `opensBrowser: false` the OAuth URL is handed to `onAuthURL` instead of the default browser.
    func runAuthCommand(
        _ command: AuthCommand,
        opensBrowser: Bool = true,
        onAuthURL: ((String) -> Void)? = nil,
        completion: @escaping (Bool, String) -> Void
    ) {
        authQueue.async { [self] in stopAuthProcess() }

        if command.kiroOrganization != nil || command == .kiroLogin || command == .kiroGoogleLogin || command == .kiroGitHubLogin {
            Task {
                let result: ConfiguredAccountImportResult
                if let organization = command.kiroOrganization {
                    result = await KiroAWSAuth.addAccount(region: organization.region, startURL: organization.startURL,
                        opensBrowser: opensBrowser, onAuthURL: onAuthURL)
                } else if command == .kiroLogin {
                    result = await KiroAWSAuth.addAccount(opensBrowser: opensBrowser, onAuthURL: onAuthURL)
                } else {
                    result = await KiroSocialAuth.addAccount(provider: command == .kiroGoogleLogin ? "Google" : "Github",
                        opensBrowser: opensBrowser, onAuthURL: onAuthURL)
                }
                await MainActor.run {
                    switch result {
                    case .success(let message):
                        completion(true, message)
                    case .failure(let message):
                        completion(false, message)
                    }
                }
            }
            return
        }

        if command.importsFromDesktopApp {
            DispatchQueue.global(qos: .userInitiated).async {
                let result = ConfiguredAccountImporter.importFromDesktopApp(for: command)
                DispatchQueue.main.async {
                    switch result {
                    case .success(let message):
                        completion(true, message)
                    case .failure(let message):
                        completion(false, message)
                    }
                }
            }
            return
        }

        guard let loginFlag = command.proxyLoginFlag else {
            completion(false, command.missingOAuthMessage)
            return
        }

        guard let executable = backendExecutable else {
            completion(false, "Part of VibeRouter is missing. Install it again.")
            return
        }
        let states = enabledProviders
        authQueue.async { [self] in
            startLogin(command, flag: loginFlag, executable: executable, enabledProviderStates: states,
                       opensBrowser: opensBrowser, onAuthURL: onAuthURL, completion: AuthCompletionBox(completion: completion))
        }
    }

    /// Runs on `authQueue`, because preparing the configuration can take seconds.
    private func startLogin(
        _ command: AuthCommand, flag loginFlag: String, executable: URL, enabledProviderStates: [String: Bool],
        opensBrowser: Bool, onAuthURL: ((String) -> Void)?, completion completionOnce: AuthCompletionBox
    ) {
        let authProcess = Process()
        authProcess.executableURL = executable

        let loginStaging: AuthLoginStaging
        do {
            let configPath = try currentConfigPath(enabledProviderStates: enabledProviderStates)
            loginStaging = try AuthLoginStaging(configPath: configPath, targetDirectory: directory)
        } catch ServerStartError.failed(let message) {
            completionOnce.finish(false, message)
            return
        } catch {
            completionOnce.finish(false, error.localizedDescription)
            return
        }
        authProcess.arguments = ["--config", loginStaging.configURL.path, "-\(loginFlag)"]
        if !opensBrowser {
            authProcess.arguments?.append("-no-browser")
        }
        
        // Create pipes for output
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let inputPipe = Pipe()
        authProcess.standardOutput = outputPipe
        authProcess.standardError = errorPipe
        authProcess.standardInput = inputPipe
        
        let capture = OutputCapture()
        let stdoutCapture = OutputCapture()
        let authURLReported = OnceFlag()

        // For Gemini login, automatically send newline to accept default project
        if case .geminiLogin = command {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Timing.geminiDefaultProjectAcceptDelay) {
                // Send newline after 3 seconds to accept default project choice
                if authProcess.isRunning {
                    if let data = "\n".data(using: .utf8) {
                        try? inputPipe.fileHandleForWriting.write(contentsOf: data)
                        NSLog("[Auth] Sent newline to accept default project")
                    }
                }
            }
        }

        // For Codex login, avoid blocking on the manual callback prompt after configured delay
        if case .codexLogin = command {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Timing.codexCallbackKeepaliveDelay) {
                // Send newline before the prompt to keep waiting for browser callback.
                if authProcess.isRunning {
                    if let data = "\n".data(using: .utf8) {
                        try? inputPipe.fileHandleForWriting.write(contentsOf: data)
                        NSLog("[Auth] Sent newline to keep Codex login waiting for callback")
                    }
                }
            }
        }
        
        // Capture all provider output (not just Copilot) for diagnostics / device codes.
        outputPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let str = String(data: data, encoding: .utf8), !str.isEmpty {
                capture.append(str)
                stdoutCapture.append(str)
                if let onAuthURL,
                   let url = Self.extractAuthURL(from: stdoutCapture.text),
                   authURLReported.claim()
                {
                    DispatchQueue.main.async { onAuthURL(url) }
                }
                if case .copilotLogin = command {
                    NSLog("[Auth] Copilot output: %@", str)
                }
            }
        }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let str = String(data: data, encoding: .utf8), !str.isEmpty {
                capture.append(str)
            }
        }
        
        // Set environment to inherit from parent
        authProcess.environment = ProcessInfo.processInfo.environment

        authProcess.terminationHandler = { [weak self] process in
            let exitCode = process.terminationStatus
            NSLog("[Auth] Process terminated with exit code: %d", exitCode)
            self?.authProcessEnded(process)
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil

            // Give CLIProxy a moment to flush the new auth JSON to disk.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.6) {
                defer { loginStaging.cleanup() }
                let changed: [URL]
                do {
                    changed = try loginStaging.importAccounts()
                } catch {
                    completionOnce.finish(false, "Could not save this account: \(error.localizedDescription)")
                    return
                }
                let names = changed.map(\.lastPathComponent)
                NSLog(
                    "[Auth] Exit %d — auth files changed: %@",
                    exitCode,
                    names.isEmpty ? "(none)" : names.joined(separator: ", ")
                )

                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .authDirectoryChanged, object: nil)
                }

                if !changed.isEmpty {
                    let list = names.joined(separator: "\n• ")
                    completionOnce.finish(
                        true,
                        "✓ Account credentials saved.\n\n• \(list)\n\nThe account list will refresh automatically."
                    )
                    return
                }

                if exitCode == 0 {
                    completionOnce.finish(
                        false,
                        "Authentication finished without saving credentials. Complete the account login and try again."
                    )
                } else {
                    let detail = capture.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message = detail.isEmpty
                        ? "Authentication exited with code \(exitCode) and no credentials were saved."
                        : "Authentication failed (exit \(exitCode)).\n\n\(String(detail.suffix(500)))"
                    completionOnce.finish(false, message)
                }
            }
        }
        
        do {
            NSLog("[Auth] Starting process: %@ with args: %@", executable.path, authProcess.arguments?.joined(separator: " ") ?? "none")
            activeAuthProcess = authProcess
            try authProcess.run()
            LocalProcess.save(authProcess.processIdentifier, to: loginPIDFile)
            NSLog("[Auth] Process started with PID: %d", authProcess.processIdentifier)

            // Early UX for Copilot device code only — final success still waits for credentials.
            if case .copilotLogin = command {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) {
                    guard authProcess.isRunning else { return }
                    if let code = Self.extractCopilotDeviceCode(from: capture.text) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        NSLog("[Auth] Copilot device code ready: %@", code)
                    }
                }
            }

            // Hard timeout so Settings cannot spin forever if the browser is abandoned.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10 * 60) { 
                guard authProcess.isRunning else { return }
                NSLog("[Auth] Login timed out after 10 minutes — terminating")
                authProcess.terminate()
                completionOnce.finish(
                    false,
                    "Authentication timed out after 10 minutes. Complete the browser login sooner, or try again."
                )
            }
        } catch {
            loginStaging.cleanup()
            activeAuthProcess = nil
            NSLog("[Auth] Failed to start: %@", error.localizedDescription)
            completionOnce.finish(false, "Failed to start auth process: \(error.localizedDescription)")
        }
    }

    /// Ensures auth completion fires exactly once (timeout vs termination race).
    private final class AuthCompletionBox {
        private let once = OnceFlag()
        private let completion: (Bool, String) -> Void

        init(completion: @escaping (Bool, String) -> Void) {
            self.completion = completion
        }

        func finish(_ success: Bool, _ message: String) {
            guard once.claim() else { return }
            DispatchQueue.main.async {
                self.completion(success, message)
            }
        }
    }

    private final class OnceFlag {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !done else { return false }
            done = true
            return true
        }
    }

    /// First standalone `https://` line printed by a `-no-browser` login (the OAuth authorize URL).
    static func extractAuthURL(from text: String) -> String? {
        for line in text.components(separatedBy: "\n").dropLast() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("https://"),
                  !trimmed.contains(" "),
                  let url = URL(string: trimmed), url.host != nil
            else { continue }
            return trimmed
        }
        return nil
    }

    private static func extractCopilotDeviceCode(from text: String) -> String? {
        if let codeRange = text.range(of: "enter the code: "),
           let endRange = text[codeRange.upperBound...].range(of: "\n")
        {
            let code = String(text[codeRange.upperBound..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !code.isEmpty { return code }
        }
        for line in text.components(separatedBy: "\n") where line.contains("enter the code:") {
            let parts = line.components(separatedBy: "enter the code:")
            if parts.count > 1 {
                let code = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !code.isEmpty { return code }
            }
        }
        return nil
    }

    /// Ends a login that is still waiting, from this run or an earlier one. It would hold the callback port.
    private func stopAuthProcess() {
        if let authProcess = activeAuthProcess {
            activeAuthProcess = nil
            if authProcess.isRunning {
                NSLog("[Auth] Ending the previous login")
                LocalProcess.stop(authProcess.processIdentifier, grace: 2) { authProcess.isRunning }
            }
            try? FileManager.default.removeItem(at: loginPIDFile)
        } else if let executable = backendExecutable {
            LocalProcess.stopLeftover(recordedIn: loginPIDFile, executable: executable)
        }
    }

    private func authProcessEnded(_ process: Process) {
        authQueue.async { [self] in
            guard activeAuthProcess === process else { return }
            activeAuthProcess = nil
            try? FileManager.default.removeItem(at: loginPIDFile)
        }
    }

    private func addLog(_ message: String) {
        NSLog("[Server] %@", message)
    }

    /// Saves a Z.AI API key to the auth directory
    func saveZaiApiKey(_ apiKey: String, completion: @escaping (Bool, String) -> Void) {
        credentialMutationQueue.async { [weak self] in
            guard let self else { return }

            do {
                let filePath = try self.zaiAPIKeyStore.save(apiKey: apiKey)
                self.addLog("✓ Z.AI API key saved to \(filePath.lastPathComponent)")
                self.refreshAuthBackedConfiguration()
                DispatchQueue.main.async {
                    completion(true, "API key saved successfully")
                }
            } catch {
                DispatchQueue.main.async {
                    completion(false, error.localizedDescription)
                }
            }
        }
    }
    
    func saveCustomProviderAPIKey(providerID: String, apiKey: String, completion: @escaping (Bool, String) -> Void) {
        credentialMutationQueue.async { [weak self] in
            guard let self else { return }

            do {
                let baseConfig: LoadedBaseConfig
                switch self.loadBaseConfigRoot() {
                case .success(let loadedBaseConfig):
                    baseConfig = loadedBaseConfig
                case .failure(let error):
                    DispatchQueue.main.async {
                        completion(false, error.message)
                    }
                    return
                }

                let customProviders = ConfigComposer.parseCustomProviders(
                    from: baseConfig.root,
                    reservedProviderIDs: ProviderCatalog.reservedCustomProviderKeys
                )
                guard let provider = customProviders.first(where: { $0.id == providerID }) else {
                    DispatchQueue.main.async {
                        completion(false, "Custom provider '\(providerID)' is not defined in config.yaml.")
                    }
                    return
                }

                if provider.inlineAPIKeys.contains(apiKey) {
                    self.addLog("✓ API key for custom provider \(providerID) already exists in config")
                    DispatchQueue.main.async {
                        completion(true, "API key already exists in config")
                    }
                    return
                }

                let saveResult = try self.customProviderCredentialStore.save(providerID: providerID, apiKey: apiKey)
                switch saveResult {
                case .created(let record):
                    self.addLog("✓ Saved API key for custom provider: \(record.providerID)")
                case .alreadyPresent(let record):
                    self.addLog("✓ Custom provider key already present: \(record.label)")
                case .reenabled(let record):
                    self.addLog("✓ Re-enabled custom provider key: \(record.label)")
                }
                self.refreshAuthBackedConfiguration()
                DispatchQueue.main.async {
                    switch saveResult {
                    case .created:
                        completion(true, "API key saved successfully")
                    case .alreadyPresent:
                        completion(true, "API key already exists")
                    case .reenabled:
                        completion(true, "API key was already stored and has been re-enabled")
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(false, error.localizedDescription)
                }
            }
        }
    }

    func refreshAuthBackedConfiguration() {
        markObservedConfigInputsCurrent()
        reloadCustomProviders()
        requestConfigUpdate()
        // A new login can serve model IDs a compatible provider also lists.
        scheduleModelDiscovery(force: true, after: 5)
    }

    private func startModelDiscovery() {
        scheduleModelDiscovery(force: false, after: 2)
        guard modelDiscoveryTimer == nil else { return }
        modelDiscoveryTimer = Timer.scheduledTimer(withTimeInterval: ProviderModelDiscovery.refreshInterval, repeats: true) { [weak self] _ in
            self?.scheduleModelDiscovery(force: true, after: 0)
        }
    }

    /// Re-reads each OpenAI-compatible provider's `/models` and hot-reloads the
    /// backend when a provider gained or lost models.
    func scheduleModelDiscovery(force: Bool, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning else { return }
            guard !self.isDiscoveringModels else {
                self.pendingModelDiscovery = (self.pendingModelDiscovery ?? false) || force
                return
            }
            self.isDiscoveringModels = true
            let mergedConfigPath = self.configStore.runtimeURL.path
            let baseRoot = try? self.loadBaseConfigRoot().get().root
            let runtimeResult = self.loadYAMLDictionary(atPath: mergedConfigPath)
            let optedOut = baseRoot.map(ProviderModelDiscovery.optedOutProviderIDs) ?? []
            Task.detached(priority: .utility) { [weak self] in
                let (changed, added): (Bool, [String: [String]])
                if case .success(let runtimeRoot) = runtimeResult {
                    let previous = ProviderModelDiscovery.load()
                    let next = await ProviderModelDiscovery.refreshed(
                        previous, runtimeRoot: runtimeRoot, optedOut: optedOut, force: force
                    )
                    if next != previous { ProviderModelDiscovery.save(next) }
                    (changed, added) = (!next.sameContent(as: previous), ProviderModelDiscovery.newModels(in: next, since: previous))
                } else {
                    (changed, added) = (false, [:])
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isDiscoveringModels = false
                    for (provider, models) in added.sorted(by: { $0.key < $1.key }) {
                        self.addLog("✓ \(provider): found \(models.count) new model(s): \(models.joined(separator: ", "))")
                    }
                    if changed {
                        self.requestConfigUpdate()
                        Self.refreshHarnessModelPickersWhenReady()
                    }
                    if let pending = self.pendingModelDiscovery {
                        self.pendingModelDiscovery = nil
                        self.scheduleModelDiscovery(force: pending, after: 0)
                    }
                }
            }
        }
    }

    /// The console always needs its key now, so there is nothing to apply. Settings still calls this
    /// until its switch is removed.
    func applyManagementAuthChange() {}

    func handleObservedConfigInputsChanged() {
        guard markObservedConfigInputsChanged() else {
            return
        }
        reloadCustomProviders()
        requestConfigUpdate()
    }
    
    @discardableResult
    func deleteCustomProviderCredential(_ credential: CustomProviderCredential) -> Bool {
        do {
            let deletedCount = try customProviderCredentialStore.delete(
                providerID: credential.providerID,
                apiKey: credential.apiKey
            )
            addLog("✓ Removed custom provider key: \(credential.label)")
            if deletedCount > 1 {
                addLog("✓ Removed \(deletedCount) duplicate credential files for \(credential.providerID)")
            }
            markObservedConfigInputsCurrent()
            reloadCustomProviders()
            requestConfigUpdate()
            return true
        } catch {
            NSLog("[ServerManager] Failed to delete custom provider credential: %@", error.localizedDescription)
            return false
        }
    }
    
    @discardableResult
    func toggleCustomProviderCredentialDisabled(_ credential: CustomProviderCredential) -> Bool {
        do {
            try customProviderCredentialStore.setDisabled(
                providerID: credential.providerID,
                apiKey: credential.apiKey,
                isDisabled: !credential.isDisabled
            )
            addLog(
                credential.isDisabled
                    ? "✓ Enabled custom provider key: \(credential.label)"
                    : "⚠️ Disabled custom provider key: \(credential.label)"
            )
            markObservedConfigInputsCurrent()
            reloadCustomProviders()
            requestConfigUpdate()
            return true
        } catch {
            NSLog("[ServerManager] Failed to toggle custom provider credential: %@", error.localizedDescription)
            return false
        }
    }
    
    func reloadCustomProviders() {
        switch loadBaseConfigRoot() {
        case .success(let config):
            clearConfigError()
            let providers = ConfigComposer.parseCustomProviders(
                from: config.root,
                reservedProviderIDs: ProviderCatalog.reservedCustomProviderKeys
            )
            let credentialRecords = loadCustomProviderCredentialRecords()
            let credentials = logicalCustomProviderCredentials(from: credentialRecords, providers: providers)

            DispatchQueue.main.async {
                self.customProviders = providers
                self.customProviderCredentials = credentials
            }
        case .failure(let error):
            publishConfigError(error.message)
            DispatchQueue.main.async {
                self.customProviders = []
                self.customProviderCredentials = [:]
            }
        }
    }
    
    /// Writes the configuration the backend runs with and returns its path.
    private func currentConfigPath(enabledProviderStates: [String: Bool]) throws -> String {
        // The same queue as `requestConfigUpdate`, so two of them never write at once.
        switch configResolutionQueue.sync(execute: { resolveConfigPath(enabledProviderStates: enabledProviderStates) }) {
        case .success(let path):
            clearConfigError()
            return path
        case .failure(let error):
            publishConfigError(error.message)
            throw ServerStartError.failed(error.message)
        }
    }

    private func resolveConfigPath(
        enabledProviderStates: [String: Bool]
    ) -> Result<String, ConfigResolutionFailure> {
        do {
            // Looking for a Kiro login can wait for kiro-cli, so it comes before the file is read.
            let kiroModelIDs = (enabledProviderStates["kiro"] ?? true) && KiroDirectProvider.hasCredentials()
                ? KiroDirectProvider.advertisedModelIDs : []
            let base = try loadBaseConfigRoot().get()
            let inputs = configInputs(base: base.root, kiroModelIDs: kiroModelIDs, enabledProviderStates: enabledProviderStates)
            for removed in try configStore.captureConsoleEdits(base: base.root, inputs: inputs) {
                disableStoredKey(removed.key, provider: removed.provider)
            }
            // The console's edits are part of the base now.
            let edited = try loadBaseConfigRoot().get()
            try configStore.write(ConfigComposer.runtimeRoot(
                base: edited.root, overlay: edited.overlay,
                inputs: configInputs(base: edited.root, kiroModelIDs: kiroModelIDs, enabledProviderStates: enabledProviderStates)
            ))
            return .success(configStore.runtimeURL.path)
        } catch let failure as ConfigResolutionFailure {
            return .failure(failure)
        } catch {
            return .failure(ConfigResolutionFailure(
                message: "VibeRouter could not save its settings in \(configStore.directory.path): \(error.localizedDescription)"
            ))
        }
    }

    private func configInputs(
        base: [String: Any], kiroModelIDs: [String], enabledProviderStates: [String: Bool]
    ) -> RuntimeConfigInputs {
        let isEnabled = { [self] (key: String) in
            isProviderEnabled(key, baseConfigRoot: base, enabledProviderStates: enabledProviderStates)
        }
        let customProviderIDs = ConfigComposer.parseCustomProviders(
            from: base, reservedProviderIDs: ProviderCatalog.reservedCustomProviderKeys
        ).map(\.id)
        return RuntimeConfigInputs(
            reservedCustomProviderKeys: ProviderCatalog.reservedCustomProviderKeys,
            disabledCustomProviderIDs: Set(customProviderIDs.filter { !isEnabled($0) }),
            disabledOAuthProviderKeys: ProviderCatalog.oauthProviderKeys.compactMap { isEnabled($0.key) ? nil : $0.value },
            zaiAPIKeys: loadZaiAPIKeys(),
            customProviderAuthRecords: loadCustomProviderCredentialRecords().map {
                ConfigProviderAuthRecord(
                    providerID: $0.providerID,
                    apiKey: OpenCodeConsoleSession.bearer(stored: $0.apiKey, providerID: $0.providerID),
                    isDisabled: $0.isDisabled
                )
            },
            includeManagedZAIProvider: isEnabled(ProviderCatalog.managedZAIProviderName),
            kiroModelIDs: isEnabled("kiro") ? kiroModelIDs : [],
            proxyPort: ProxyPorts.client,
            localAPIKey: LocalAPIKey.current,
            ownAccessKeys: [LocalAPIKey.current] + (LocalAPIKey.acceptsLegacyShared ? [LocalAPIKey.legacyShared] : []),
            discoveredModels: ProviderModelDiscovery.load(),
            managementKey: ManagementCredentials.secretKey
        )
    }

    /// The console removed a key that the app keeps in its own file. Off rather than deleted, so
    /// the user can turn it on again in Settings.
    private func disableStoredKey(_ key: String, provider: String) {
        for record in loadCustomProviderCredentialRecords() where record.providerID == provider
            && !record.isDisabled && OpenCodeConsoleSession.bearer(stored: record.apiKey, providerID: provider) == key {
            do {
                try customProviderCredentialStore.setDisabled(providerID: provider, apiKey: record.apiKey, isDisabled: true)
                NSLog("[Server] Turned off a key for %@ that was removed in the console", provider)
            } catch {
                NSLog("[Server] Could not turn off a key for %@: %@", provider, error.localizedDescription)
            }
        }
        reloadCustomProviders()
    }

    private func bundledConfigPath() -> String? {
        resources?.appendingPathComponent("config.yaml").path
    }

    private func loadBaseConfigRoot() -> Result<LoadedBaseConfig, ConfigResolutionFailure> {
        guard let bundledConfigPath = bundledConfigPath() else {
            return .failure(ConfigResolutionFailure(message: "Could not locate the bundled config.yaml in the app bundle."))
        }
        let bundledRootResult = loadYAMLDictionary(atPath: bundledConfigPath)
        guard case .success(let bundledRoot) = bundledRootResult else {
            if case .failure(let error) = bundledRootResult {
                return .failure(error)
            }
            return .failure(ConfigResolutionFailure(message: "Could not load the bundled config at \(bundledConfigPath)."))
        }
        
        let overlay = configStore.overlay
        let userConfigPath = directory
            .appendingPathComponent(CustomProviderConstants.userConfigFilename)
            .path
        guard FileManager.default.fileExists(atPath: userConfigPath) else {
            return validatedLoadedBaseConfig(root: bundledRoot, overlay: overlay)
        }
        
        let userRootResult = loadYAMLDictionary(atPath: userConfigPath)
        guard case .success(let userRoot) = userRootResult else {
            if case .failure(let error) = userRootResult {
                return .failure(error)
            }
            return .failure(ConfigResolutionFailure(message: "Could not load the user config at \(userConfigPath)."))
        }
        
        let mergedRoot = ConfigComposer.composeAdditiveBaseConfig(
            bundledRoot: bundledRoot,
            userRoot: userRoot
        )
        
        return validatedLoadedBaseConfig(root: mergedRoot, overlay: overlay)
    }
    
    private func loadYAMLDictionary(atPath path: String) -> Result<[String: Any], ConfigResolutionFailure> {
        do {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            guard let loaded = try Yams.load(yaml: content) else {
                return .success([:])
            }
            guard let dictionary = ConfigComposer.stringKeyedDictionary(loaded) else {
                return .failure(ConfigResolutionFailure(message: "Config at \(path) must be a YAML mapping at the root."))
            }
            return .success(dictionary)
        } catch {
            return .failure(ConfigResolutionFailure(message: "Failed to parse YAML at \(path): \(error.localizedDescription)"))
        }
    }

    private func validatedLoadedBaseConfig(
        root: [String: Any],
        overlay: [String: Any]
    ) -> Result<LoadedBaseConfig, ConfigResolutionFailure> {
        let validationErrors = ConfigComposer.validateCustomProviders(
            in: root,
            reservedProviderIDs: ProviderCatalog.reservedCustomProviderKeys
        )
        guard validationErrors.isEmpty else {
            return .failure(
                ConfigResolutionFailure(
                    message: "Invalid custom provider configuration. \(validationErrors.joined(separator: " "))"
                )
            )
        }
        var overlay = overlay
        var edited = ConsoleSettings.applying(overlay, to: root)
        let problems = ConfigComposer.validateCustomProviders(in: edited, reservedProviderIDs: ProviderCatalog.reservedCustomProviderKeys)
        if !problems.isEmpty {
            // A provider the console saved half-finished must not keep everything else from starting.
            NSLog("[Server] Leaving out the providers from the console: %@", problems.joined(separator: " "))
            overlay[ConsoleSettings.providersKey] = nil
            edited = ConsoleSettings.applying(overlay, to: root)
        }
        return .success(LoadedBaseConfig(root: edited, overlay: overlay))
    }

    private func currentObservedConfigInputsFingerprint() -> String {
        ConfigInputFingerprint.compute(
            in: directory,
            userConfigFilename: CustomProviderConstants.userConfigFilename
        )
    }

    private func markObservedConfigInputsCurrent() {
        let fingerprint = currentObservedConfigInputsFingerprint()
        configInputStateQueue.sync {
            observedConfigInputsFingerprint = fingerprint
        }
    }

    private func markObservedConfigInputsChanged() -> Bool {
        let fingerprint = currentObservedConfigInputsFingerprint()
        return configInputStateQueue.sync {
            guard fingerprint != observedConfigInputsFingerprint else {
                return false
            }
            observedConfigInputsFingerprint = fingerprint
            return true
        }
    }
    
    var activeZaiAPIKeys: [String] {
        loadZaiAPIKeys()
    }

    private func loadZaiAPIKeys() -> [String] {
        let loadResult = zaiAPIKeyStore.loadActiveAPIKeys()
        for issue in loadResult.issues {
            NSLog("[ServerManager] Ignoring Z.AI API key file at %@: %@", issue.filePath.path, issue.message)
        }
        return loadResult.apiKeys
    }
    
    private func loadCustomProviderCredentialRecords() -> [CustomProviderCredentialRecord] {
        let loadResult = customProviderCredentialStore.loadAll()
        for issue in loadResult.issues {
            NSLog("[ServerManager] Ignoring custom provider credential file at %@: %@", issue.filePath.path, issue.message)
        }
        return loadResult.records
    }

    private func logicalCustomProviderCredentials(
        from records: [CustomProviderCredentialRecord],
        providers: [CustomProviderDefinition]
    ) -> [String: [CustomProviderCredential]] {
        let providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        let groupedRecords = Dictionary(
            grouping: records.filter { providersByID[$0.providerID] != nil },
            by: { CustomProviderCredentialKey(providerID: $0.providerID, apiKey: $0.apiKey) }
        )

        let logicalCredentials = groupedRecords.compactMapValues { groupedRecords -> CustomProviderCredential? in
            guard let sampleRecord = groupedRecords.first,
                  let provider = providersByID[sampleRecord.providerID],
                  !provider.inlineAPIKeys.contains(sampleRecord.apiKey) else {
                return nil
            }

            let preferredRecord = groupedRecords.sorted { lhs, rhs in
                if lhs.isDisabled != rhs.isDisabled {
                    return !lhs.isDisabled
                }

                let labelComparison = lhs.label.localizedCaseInsensitiveCompare(rhs.label)
                if labelComparison != .orderedSame {
                    return labelComparison == .orderedAscending
                }

                return lhs.filePath.lastPathComponent < rhs.filePath.lastPathComponent
            }.first!

            return CustomProviderCredential(
                providerID: sampleRecord.providerID,
                apiKey: sampleRecord.apiKey,
                label: preferredRecord.label,
                isDisabled: groupedRecords.allSatisfy { $0.isDisabled }
            )
        }

        return Dictionary(grouping: logicalCredentials.values, by: \.providerID).mapValues { credentials in
            credentials.sorted { lhs, rhs in
                if lhs.isDisabled != rhs.isDisabled {
                    return !lhs.isDisabled
                }

                let labelComparison = lhs.label.localizedCaseInsensitiveCompare(rhs.label)
                if labelComparison != .orderedSame {
                    return labelComparison == .orderedAscending
                }

                return lhs.id < rhs.id
            }
        }
    }
    
    private func publishConfigError(_ message: String) {
        let update = {
            let shouldLog = self.configErrorMessage != message
            self.configErrorMessage = message
            if shouldLog {
                self.addLog("❌ \(message)")
            }
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func clearConfigError() {
        let update = {
            self.configErrorMessage = nil
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func requestConfigUpdate() {
        let update: () -> Void = { [weak self] in
            self?.beginConfigUpdateEvaluation()
        }
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    private func beginConfigUpdateEvaluation() {
        assert(Thread.isMainThread, "beginConfigUpdateEvaluation must run on the main thread")

        guard !isResolvingConfigUpdate else {
            hasPendingConfigUpdate = true
            return
        }

        let enabledProviderSnapshot = enabledProviders
        hasPendingConfigUpdate = false
        isResolvingConfigUpdate = true

        configResolutionQueue.async { [weak self] in
            guard let self else {
                return
            }

            let result = self.resolveConfigPath(enabledProviderStates: enabledProviderSnapshot)
            DispatchQueue.main.async { [weak self] in
                self?.finishConfigUpdateResolution(result)
            }
        }
    }

    private func finishConfigUpdateResolution(_ result: Result<String, ConfigResolutionFailure>) {
        assert(Thread.isMainThread, "finishConfigUpdateResolution must run on the main thread")

        isResolvingConfigUpdate = false

        guard !hasPendingConfigUpdate else {
            requestConfigUpdate()
            return
        }

        switch result {
        case .success:
            clearConfigError()
        case .failure(let error):
            publishConfigError(error.message)
            return
        }

        if isRunning {
            addLog("Config updated (hot reload)")
            // Picks up a provider or key added by this update; cached lists are not refetched.
            scheduleModelDiscovery(force: false, after: 1)
        }
    }
    
}

enum AuthCommand: Equatable {
    case claudeLogin
    case codexLogin
    case copilotLogin
    case geminiLogin
    case kimiLogin
    case qwenLogin(email: String)
    case antigravityLogin
    case kiroLogin
    case kiroOrganizationLogin(startURL: String, region: String)
    case kiroGoogleLogin
    case kiroGitHubLogin
    case kiroImport
    case xaiLogin
    case cursorLogin
    case codebuddyLogin
    case gitlabLogin
    case kiloLogin

    /// Login flags this bundled `cli-proxy-api-plus` actually implements.
    /// Anything else must not be spawned — Go `flag.Parse` exits immediately and
    /// concurrent stdout/stderr capture used to crash the menu bar app.
    var proxyLoginFlag: String? {
        switch self {
        case .claudeLogin: return "claude-login"
        case .codexLogin: return "codex-login"
        case .geminiLogin: return "login"
        case .kimiLogin: return "kimi-login"
        case .antigravityLogin: return "antigravity-login"
        case .xaiLogin: return "xai-login"
        default: return nil
        }
    }

    var importsFromDesktopApp: Bool {
        switch self {
        case .kiroImport, .cursorLogin, .copilotLogin:
            return true
        default:
            return false
        }
    }

    var kiroOrganization: (startURL: String, region: String)? {
        if case let .kiroOrganizationLogin(startURL, region) = self { return (startURL, region) }
        return nil
    }

    var opensBrowser: Bool {
        kiroOrganization != nil || proxyLoginFlag != nil || self == .kiroLogin || self == .kiroGoogleLogin || self == .kiroGitHubLogin
    }

    var supportsCopyLink: Bool {
        opensBrowser
    }

    var missingOAuthMessage: String {
        "This build has no in-app OAuth login for this provider. Paste token JSON, or import a signed-in desktop app."
    }
}
