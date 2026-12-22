import AppKit
import SwiftUI

/// Everything the user can do to an account, from the panel, Settings, the welcome or a notification.
/// Each provider has its own progress and its own result, shown where the action was taken.
@MainActor
final class AccountActions: ObservableObject {
    static let shared = AccountActions()

    struct SignIn: Equatable {
        let attempt: UUID
        /// Set when the user asked for a link instead of the browser.
        var link: String?
        /// Reading a login from another app finishes by itself, so there is nothing to cancel.
        var canCancel: Bool
    }

    /// What a provider needs before it can sign in. Anything but `.browser` opens a form in Settings.
    enum Form: Identifiable, Equatable {
        case pasteTokens(ServiceType)
        case zaiKey
        case customKey(CustomProviderDefinition)
        case kiroOrganization(copyLink: Bool)

        var id: String {
            switch self {
            case .pasteTokens(let type): return "paste-\(type.rawValue)"
            case .zaiKey: return "zai"
            case .customKey(let provider): return "key-\(provider.id)"
            case .kiroOrganization(let copyLink): return "kiro-\(copyLink)"
            }
        }
    }

    /// Keyed by `ServiceType.rawValue`, or the provider ID for API-key providers.
    @Published private(set) var signIns: [String: SignIn] = [:]
    @Published private(set) var busy: Set<String> = []
    @Published var notices: [String: InlineNotice] = [:]
    /// The form Settings shows as a sheet.
    @Published var form: Form?

    private(set) var serverManager: ServerManager?
    private(set) var authManager: AuthManager?
    /// Opens Settings, for forms asked for from the panel or a notification.
    var openSettings: () -> Void = {}

    typealias AuthRunner = (AuthCommand, Bool, ((String) -> Void)?, @escaping (Bool, String) -> Void) -> Void
    private var runAuth: AuthRunner = { _, _, _, done in done(false, "") }
    private var cancelAuth: () -> Void = {}

    func configure(serverManager: ServerManager, authManager: AuthManager) {
        self.serverManager = serverManager
        self.authManager = authManager
        configure(
            runAuth: { serverManager.runAuthCommand($0, opensBrowser: $1, onAuthURL: $2, completion: $3) },
            cancelAuth: { serverManager.cancelSignIn() }
        )
    }

    /// Tests pass their own runner.
    func configure(runAuth: @escaping AuthRunner, cancelAuth: @escaping () -> Void) {
        self.runAuth = runAuth
        self.cancelAuth = cancelAuth
    }

    func isBusy(_ key: String) -> Bool { signIns[key] != nil || busy.contains(key) }

    // MARK: - Signing in

    /// The way in for this provider: the browser where it has one, otherwise the right form.
    func addAccount(_ type: ServiceType, copyLink: Bool = false) {
        switch type.connectionAction {
        case .promptForZAIAPIKey: show(.zaiKey)
        case .managedInSettings, .promptForQwenEmail: show(.pasteTokens(type))
        case .authCommand(let command):
            if command.opensBrowser || command.importsFromDesktopApp {
                signIn(type, command: command, copyLink: copyLink)
            } else {
                show(.pasteTokens(type))
            }
        }
    }

    /// Repeats the sign-in this account was made with.
    func signInAgain(_ account: AuthAccount) {
        guard account.type == .kiro else {
            if account.type == .opencodeGo || account.type == .experientialLabs {
                let id = account.type.rawValue
                if let provider = serverManager?.customProviders.first(where: { $0.id == id }) { show(.customKey(provider)) }
                return
            }
            return addAccount(account.type)
        }
        signIn(.kiro, command: Self.kiroCommand(for: NativeUsageFetcher.readAuthPayload(at: account.filePath) ?? [:]))
    }

    /// Kiro has four sign-in methods, and only the original one reaches the same account.
    static func kiroCommand(for payload: [String: Any]) -> AuthCommand {
        let flat = TokenRefreshService.flattenedAuth(payload)
        let text = { (key: String) in (flat[key] as? String) ?? "" }
        switch text("provider").lowercased() {
        case "google": return .kiroGoogleLogin
        case "github": return .kiroGitHubLogin
        default: break
        }
        let startURL = text("start_url")
        if !startURL.isEmpty, startURL != KiroAWSAuth.builderIDStartURL {
            return .kiroOrganizationLogin(startURL: startURL, region: text("region").isEmpty ? KiroAWSAuth.defaultRegion : text("region"))
        }
        return .kiroLogin
    }

    func signIn(_ type: ServiceType, command: AuthCommand, copyLink: Bool = false) {
        // One browser sign-in can wait at a time. Say so on the row it ends, not as a failure.
        for (key, other) in signIns where other.canCancel {
            signIns[key] = nil
            if key != type.rawValue {
                notices[key] = InlineNotice(text: "This sign-in stopped because you started another one. Start it again when you are ready.")
            }
        }
        let key = type.rawValue
        let attempt = UUID()
        let started = Date()
        let known = Set(authManager?.accounts(for: type).map(\.id) ?? [])
        signIns[key] = SignIn(attempt: attempt, link: nil, canCancel: command.opensBrowser)
        notices[key] = nil
        let onURL: ((String) -> Void)? = copyLink ? { [weak self] url in
            Task { @MainActor in
                guard let self, self.signIns[key]?.attempt == attempt else { return }
                self.signIns[key]?.link = url
                Self.copy(url)
            }
        } : nil
        runAuth(command, !copyLink, onURL) { [weak self] success, output in
            Task { @MainActor in
                // A cancelled or replaced attempt still reports a failure when its process ends.
                guard let self, self.signIns[key]?.attempt == attempt else { return }
                self.signIns[key] = nil
                self.notices[key] = Self.signInNotice(type, command: command, success: success, output: output)
                if success { self.clearHealth(type, savedAfter: started, known: known) }
                self.reload()
            }
        }
    }

    func cancelSignIn(_ type: ServiceType) {
        guard signIns[type.rawValue]?.canCancel == true else { return }
        signIns[type.rawValue] = nil
        notices[type.rawValue] = nil
        cancelAuth()
    }

    /// Only logins that were really written again are healthy; the browser may have used another account.
    private func clearHealth(_ type: ServiceType, savedAfter started: Date, known: Set<String>) {
        for account in authManager?.accounts(for: type) ?? [] where known.contains(account.id) {
            let saved = (try? FileManager.default.attributesOfItem(atPath: account.filePath.path))?[.modificationDate] as? Date
            if let saved, saved >= started { AccountHealth.clear(account.id) }
        }
    }

    static func signInNotice(_ type: ServiceType, command: AuthCommand, success: Bool, output: String) -> InlineNotice {
        let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if success { return InlineNotice(text: "Signed in to \(type.displayName).") }
        if command.importsFromDesktopApp {
            return InlineNotice(text: "No \(type.displayName) sign-in was found on this Mac. Sign in to the \(type.displayName) app first, then try again.",
                                isError: true, details: detail)
        }
        if detail.localizedCaseInsensitiveContains("timed out") {
            return InlineNotice(text: "The sign-in was not finished within 10 minutes. Try again.", isError: true)
        }
        return InlineNotice(text: "The sign-in did not finish. Try again and complete every step in the browser.", isError: true, details: detail)
    }

    // MARK: - Importing

    func importAccount(_ account: DiscoveredConfiguredAccount) { importAccounts([account]) }

    /// Imports one after another, then says once how it went.
    func importAccounts(_ accounts: [DiscoveredConfiguredAccount]) {
        guard !accounts.isEmpty, !busy.contains(Self.importKey) else { return }
        busy.insert(Self.importKey)
        notices[Self.importKey] = nil
        Task {
            var failures: [String] = []
            for account in accounts {
                if let problem = await importOne(account) { failures.append("\(account.displayName): \(problem)") }
            }
            busy.remove(Self.importKey)
            notices[Self.importKey] = Self.importNotice(accounts, failures: failures)
            reload()
            serverManager?.refreshAuthBackedConfiguration()
        }
    }

    static let importKey = "import"

    static func importNotice(_ accounts: [DiscoveredConfiguredAccount], failures: [String]) -> InlineNotice {
        let imported = accounts.count - failures.count
        let added = accounts.count == 1 ? "Imported \(accounts[0].displayName) from \(accounts[0].sourceAppName)."
            : "Imported \(imported) account\(imported == 1 ? "" : "s")."
        guard !failures.isEmpty else { return InlineNotice(text: added) }
        let failed = failures.count == 1 ? "1 account could not be imported." : "\(failures.count) accounts could not be imported."
        return InlineNotice(text: (imported > 0 ? added + " " : "") + failed + " Open the app it comes from, sign in there, then try again.",
                            isError: true, details: failures.joined(separator: "\n"))
    }

    /// Nil on success, otherwise what went wrong.
    private func importOne(_ account: DiscoveredConfiguredAccount) async -> String? {
        guard let serverManager else { return "VibeRouter is still starting." }
        if case let .opencodeGo(apiKey) = account.importKind, let providerID = account.customProviderID {
            return await result { serverManager.saveCustomProviderAPIKey(providerID: providerID, apiKey: apiKey, completion: $0) }
        }
        if case let .zaiAPIKey(apiKey) = account.importKind {
            return await result { serverManager.saveZaiApiKey(apiKey, completion: $0) }
        }
        if account.importKind == .kiroIDE {
            return await result { self.runAuth(.kiroImport, true, nil, $0) }
        }
        let outcome = await Task.detached(priority: .userInitiated) { ConfiguredAccountImporter.importAccount(account) }.value
        if case .failure(let message) = outcome { return message }
        return nil
    }

    private func result(_ run: (@escaping (Bool, String) -> Void) -> Void) async -> String? {
        await withCheckedContinuation { continuation in
            run { success, output in continuation.resume(returning: success ? nil : (output.isEmpty ? "No details." : output)) }
        }
    }

    // MARK: - Keys and tokens

    func addPastedTokens(_ text: String, to type: ServiceType) {
        switch ManualTokenImporter.importPasted(text, preferredType: type) {
        case .success: notices[type.rawValue] = InlineNotice(text: "Added a \(type.displayName) account.")
        case .failure(let message): notices[type.rawValue] = InlineNotice(text: message, isError: true)
        }
        reload()
        serverManager?.refreshAuthBackedConfiguration()
    }

    func addZAIKey(_ key: String) {
        saveKey(ServiceType.zai.rawValue, name: ServiceType.zai.displayName) { [serverManager] done in
            serverManager?.saveZaiApiKey(key, completion: done)
        }
    }

    func addKey(_ key: String, to provider: CustomProviderDefinition) {
        saveKey(provider.id, name: provider.title) { [serverManager] done in
            serverManager?.saveCustomProviderAPIKey(providerID: provider.id, apiKey: key, completion: done)
        }
    }

    private func saveKey(_ id: String, name: String, save: (@escaping (Bool, String) -> Void) -> Void) {
        busy.insert(id)
        notices[id] = nil
        save { [weak self] success, output in
            Task { @MainActor in
                guard let self else { return }
                self.busy.remove(id)
                self.notices[id] = success
                    ? InlineNotice(text: output.contains("already") ? "\(name) already has this key." : "Added the \(name) key.")
                    : InlineNotice(text: "The \(name) key could not be saved.", isError: true, details: output)
                self.reload()
            }
        }
    }

    // MARK: - Managing

    func renew(_ account: AuthAccount) {
        let key = account.id
        busy.insert(key)
        notices[key] = nil
        Task {
            let ok = await TokenRefreshService.refreshAccountFile(account.filePath, force: true)
            busy.remove(key)
            notices[key] = ok
                ? InlineNotice(text: "Sign-in renewed.")
                : InlineNotice(text: "The sign-in could not be renewed. Check your connection, or sign in again.", isError: true)
        }
    }

    static let renewAllKey = "renew-all"

    func renewAll() {
        let accounts = ServiceType.allCases.flatMap { authManager?.accounts(for: $0) ?? [] }
            .filter { !$0.isDisabled && TokenRefreshService.canRefresh(file: $0.filePath) }
        busy.insert(Self.renewAllKey)
        notices[Self.renewAllKey] = nil
        Task {
            var failed: [String] = []
            for account in accounts where await !TokenRefreshService.refreshAccountFile(account.filePath, force: true) {
                failed.append("\(account.type.displayName): \(AccountName.text(for: account))")
            }
            busy.remove(Self.renewAllKey)
            if accounts.isEmpty {
                notices[Self.renewAllKey] = InlineNotice(text: "No connected account needs renewing.")
            } else if failed.isEmpty {
                notices[Self.renewAllKey] = InlineNotice(text: accounts.count == 1 ? "Renewed 1 sign-in." : "Renewed \(accounts.count) sign-ins.")
            } else {
                notices[Self.renewAllKey] = InlineNotice(
                    text: "Renewed \(accounts.count - failed.count) of \(accounts.count) sign-ins. Sign in again for the rest.",
                    isError: true, details: failed.joined(separator: "\n"))
            }
        }
    }

    func setDisabled(_ account: AuthAccount) {
        let name = AccountName.text(for: account)
        if authManager?.toggleAccountDisabled(account) == true {
            serverManager?.refreshAuthBackedConfiguration()
            notices[account.type.rawValue] = InlineNotice(text: account.isDisabled ? "Turned on \(name)." : "Turned off \(name).")
        } else {
            notices[account.type.rawValue] = InlineNotice(text: "\(name) could not be changed. Try again.", isError: true)
        }
    }

    /// The backend watches the accounts folder, so running requests on other accounts go on.
    func remove(_ account: AuthAccount) {
        let name = AccountName.text(for: account)
        guard authManager?.deleteAccount(account) == true else {
            notices[account.type.rawValue] = InlineNotice(text: "\(name) could not be removed. Try again.", isError: true)
            return
        }
        AccountHealth.clear(account.id)
        AppSettings.shared.accountNicknames[account.id] = nil
        serverManager?.refreshAuthBackedConfiguration()
        notices[account.type.rawValue] = InlineNotice(text: "Removed \(name).")
    }

    func setDisabled(_ key: CustomProviderCredential, of provider: CustomProviderDefinition) {
        let ok = serverManager?.toggleCustomProviderCredentialDisabled(key) == true
        notices[provider.id] = ok
            ? InlineNotice(text: key.isDisabled ? "Turned on \(key.label)." : "Turned off \(key.label).")
            : InlineNotice(text: "\(key.label) could not be changed. Try again.", isError: true)
    }

    func remove(_ key: CustomProviderCredential, of provider: CustomProviderDefinition) {
        let ok = serverManager?.deleteCustomProviderCredential(key) == true
        notices[provider.id] = ok
            ? InlineNotice(text: "Removed \(key.label).")
            : InlineNotice(text: "\(key.label) could not be removed. Try again.", isError: true)
    }

    // MARK: - Helpers

    func show(_ form: Form) {
        self.form = form
        openSettings()
    }

    private func reload() {
        authManager?.refreshInBackground()
        NotificationCenter.default.post(name: .authDirectoryChanged, object: nil)
    }

    /// Only ever called from a button that says Copy, or a menu item that says it copies.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Finds this Mac's existing logins that are not in VibeRouter yet.
@MainActor
final class FoundAccounts: ObservableObject {
    @Published var accounts: [DiscoveredConfiguredAccount] = []
    @Published private(set) var isSearching = false
    private var task: Task<Void, Never>?

    func search(authManager: AuthManager, serverManager: ServerManager) {
        task?.cancel()
        isSearching = true
        let connected = authManager.serviceAccounts
        let keys = serverManager.activeZaiAPIKeys
        let credentials = serverManager.customProviderCredentials
        task = Task {
            let found = await Task.detached(priority: .userInitiated) {
                ConfiguredAccountDiscovery.discoverAllImportable(
                    connectedAccounts: { connected[$0]?.accounts ?? [] }, zaiAPIKeys: keys, customCredentials: credentials
                )
            }.value
            guard !Task.isCancelled else { return }
            accounts = found
            isSearching = false
        }
    }
}
