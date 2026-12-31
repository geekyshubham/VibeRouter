import CryptoKit
import Foundation

/// Keeps the accounts of this Mac and of the server the same.
///
/// The newer sign-in of an account wins, whoever has it. Everything else about an account comes
/// from the server, except whether it is turned off, which both can change.
enum AccountSync {
    struct Copy {
        let name: String
        let digest: String
        let content: [String: Any]
    }

    /// An account as it was when both sides last agreed. Holds no secrets.
    struct Agreed: Codable, Equatable {
        var remoteName: String
        var local: String
        var remote: String
        var isOff: Bool
    }

    struct State: Codable, Equatable {
        /// By the file name on this Mac.
        var accounts: [String: Agreed] = [:]
        var providerKeys: Set<String> = []

        var sharedAccounts: Set<String> { Set(accounts.keys) }

        private static var file: URL { ServerConnection.folder.appendingPathComponent("synced.json") }

        static func load() -> State {
            (try? JSONDecoder().decode(State.self, from: Data(contentsOf: file))) ?? State()
        }

        func save() throws {
            try PrivateFile.makeFolder(ServerConnection.folder)
            try PrivateFile.write(JSONEncoder().encode(self), to: Self.file)
        }
    }

    /// The account types the server can use. Copilot and Cursor stay on this Mac.
    static let sharedKinds: Set<String> = ["claude", "codex", "antigravity", "gemini", "gemini-cli", "xai", "kiro", "kimi", "vertex"]

    static func isShared(_ content: [String: Any]) -> Bool {
        (content["type"] as? String).map { sharedKinds.contains($0.lowercased()) } ?? false
    }

    static func digest(_ content: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: content, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - What belongs to whom

    /// Change together with a renewal, so they are never mixed from two copies.
    static let signInFields: Set<String> = [
        "access_token", "refresh_token", "id_token", "token", "tokens", "token_type", "expires_in", "expires_at", "expired", "expiry",
        "timestamp", "last_refresh", "accessToken", "refreshToken", "expiresAt", "plan_type",
    ]
    /// What the owner chose for an account in the server's console.
    static let settingFields: Set<String> = [
        "nickname", "prefix", "proxy_url", "priority", "note", "headers", "websockets",
        "excluded_models", "excluded-models", "disable_cooling", "disable-cooling", "request_retry", "request-retry",
    ]
    /// Only mean something on this Mac.
    static let macFields: Set<String> = [TokenRefreshService.parkedRefreshTokenKey, AccountRenewal.receivedAtKey]

    private static let refreshFields: Set<String> = ["refresh_token", "refreshToken"]

    /// What the server gets. A login that Claude Code on this Mac keeps renewing goes without its
    /// refresh token, because whoever used that second would end the login.
    static func forServer(_ local: [String: Any], isHeld: Bool = false) -> [String: Any] {
        local.filter { !macFields.contains($0.key) && !(isHeld && refreshFields.contains($0.key)) }
    }

    enum Side { case local, remote }

    /// Whose sign-in both sides should use. Nil when it is the same, or when each keeps its own.
    static func newerSignIn(local: [String: Any], remote: [String: Any], isHeld: Bool = false, localIsRefused: Bool = false) -> Side? {
        let localAccess = access(local), remoteAccess = access(remote)
        let localRefresh = TokenRefreshService.refreshToken(from: local), remoteRefresh = TokenRefreshService.refreshToken(from: remote)
        if isHeld || (localRefresh == nil && AccountCredentialIdentity.value(local, [TokenRefreshService.parkedRefreshTokenKey]) != nil) {
            // Claude Code renews this one. The server can use its access token, unless it has a sign-in of its own.
            return remoteRefresh == nil && localAccess != remoteAccess && isLater(local, than: remote) ? .local : nil
        }
        if localAccess == remoteAccess, localRefresh == remoteRefresh { return nil }
        if localIsRefused, remoteAccess != nil { return .remote }
        if (localRefresh == nil) != (remoteRefresh == nil) { return localRefresh == nil ? .remote : .local }
        return isLater(local, than: remote) ? .local : .remote
    }

    private static func access(_ content: [String: Any]) -> String? {
        AccountCredentialIdentity.access(AccountCredentialIdentity.flattened(content))
    }

    private static func isLater(_ a: [String: Any], than b: [String: Any]) -> Bool {
        let (endA, endB) = (TokenRefreshService.accessTokenExpiry(from: a), TokenRefreshService.accessTokenExpiry(from: b))
        if let endA, let endB, abs(endA.timeIntervalSince(endB)) >= 1 { return endA > endB }
        let formatter = ISO8601DateFormatter(), precise = ISO8601DateFormatter()
        precise.formatOptions.insert(.withFractionalSeconds)
        func renewed(_ content: [String: Any]) -> Date {
            guard let text = content["last_refresh"] as? String else { return .distantPast }
            return formatter.date(from: text) ?? precise.date(from: text) ?? .distantPast
        }
        return renewed(a) > renewed(b)
    }

    /// What each side should have. Nil when the two are not the same account after all.
    static func merge(local: [String: Any], remote: [String: Any], agreed: Agreed?, isHeld: Bool = false, localIsRefused: Bool = false)
        -> (local: [String: Any], remote: [String: Any], signIn: Side?)? {
        guard !AccountCredentialIdentity.hasConflict(local, remote) else { return nil }
        let winner = newerSignIn(local: local, remote: remote, isHeld: isHeld, localIsRefused: localIsRefused)
        var newLocal = local, newRemote = remote
        switch winner {
        case .local:
            newRemote = remote.filter { !signInFields.contains($0.key) && !macFields.contains($0.key) }
            for (key, value) in forServer(local, isHeld: isHeld) where !settingFields.contains(key) { newRemote[key] = value }
        case .remote:
            newLocal = local.filter { !signInFields.contains($0.key) && !macFields.contains($0.key) }
            for (key, value) in remote where !macFields.contains(key) { newLocal[key] = value }
        case nil:
            break
        }
        for field in settingFields { newLocal[field] = remote[field] }

        let localOff = local["disabled"] as? Bool ?? false, remoteOff = remote["disabled"] as? Bool ?? false
        let isOff = agreed.map { localOff != $0.isOff ? localOff : remoteOff } ?? remoteOff
        // A missing value means on, and adding it would look like a change.
        newLocal["disabled"] = localOff == isOff ? local["disabled"] : isOff
        newRemote["disabled"] = remoteOff == isOff ? remote["disabled"] : isOff
        return (newLocal, newRemote, winner)
    }

    // MARK: - Removed on this Mac

    /// Accounts that were removed here and that the server still has to remove. One empty file
    /// each, so the app and the `viberouter` command can both add to them.
    enum Removals {
        private static var folder: URL { ServerConnection.folder.appendingPathComponent("removed") }

        static func add(_ name: String) {
            guard ServerConnection.load() != nil else { return }
            try? PrivateFile.makeFolder(folder)
            try? PrivateFile.write(Data(), to: folder.appendingPathComponent(name))
        }

        static func all() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        }

        static func done(_ name: String) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }
}

/// What the sync needs from the server.
protocol AccountServer {
    func accounts() async throws -> (accounts: [AccountSync.Copy], providerKeys: Set<String>)
    /// The new digest, or nil when the account changed since `seen` was read. An empty `seen` adds an account.
    func save(_ name: String, seen: String, content: [String: Any]) async throws -> String?
    func remove(_ name: String) async throws
    func addKey(_ provider: AccountSync.ProviderKey) async throws
    func removeKey(provider: String, digest: String) async throws
}

extension AccountSync {
    /// An API key with everything the server needs to use its provider.
    struct ProviderKey {
        let provider: String
        let key: String
        let definition: [String: Any]

        var digest: String { AccountCredentialIdentity.digest(key.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var id: String { AccountSync.keyID(provider, digest) }
    }

    static func keyID(_ provider: String, _ digest: String) -> String { provider.lowercased() + "|" + digest }

    /// One pass. Runs again after any change, and whatever failed is tried again then.
    struct Pass {
        let directory: URL
        let server: AccountServer
        /// Nil when they could not be read, which must not look like they were removed.
        var providerKeys: [ProviderKey]? = nil
        /// Replaces a sign-in in the other tools on this Mac that share it.
        var handOn: (_ file: URL, _ before: [String: Any], _ after: [String: Any]) async -> Void = { _, _, _ in }
        /// Whether Claude Code on this Mac renews the login.
        var isHeld: ([String: Any]) -> Bool = { _ in false }
        var isRefused: (String) -> Bool = { AccountHealth.needsSignInReason($0) != nil }

        func run(_ state: inout State) async throws {
            let (remote, remoteKeys) = try await server.accounts()
            var remaining = Dictionary(remote.filter { isShared($0.content) }.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            var locals = localCopies()
            let present = Set(locals.keys)

            for name in Removals.all() {
                // Not when signed in again since, and only the account that both sides agreed on.
                if locals[name] == nil, let agreed = state.accounts[name], let gone = remaining[agreed.remoteName] {
                    try await server.remove(gone.name)
                    remaining[gone.name] = nil
                    NSLog("[Sync] Removed an account from the server")
                }
                if locals[name] == nil { state.accounts[name] = nil }
                Removals.done(name)
            }

            // The names agree almost always. After that, whoever is the same person.
            var pairs: [(Copy, Copy)] = []
            for (name, local) in locals {
                guard let match = remaining[state.accounts[name]?.remoteName ?? name] ?? remaining[name] else { continue }
                pairs.append((local, match))
                remaining[match.name] = nil
                locals[name] = nil
            }
            for (name, local) in locals {
                guard let match = remaining.values.first(where: { AccountCredentialIdentity.sameAccount(local.content, $0.content) }) else { continue }
                pairs.append((local, match))
                remaining[match.name] = nil
                locals[name] = nil
            }

            for (local, match) in pairs { try await bring(local, match, &state) }
            let known = pairs.contains { state.accounts[$0.0.name] != nil }
            for local in locals.values { try await onlyHere(local, serverIsKnown: known, &state) }
            for only in remaining.values where !pairs.contains(where: { AccountCredentialIdentity.sameAccount($0.0.content, only.content) }) {
                onlyThere(only, &state)
            }
            // One removed while this ran is kept, so the next pass knows which account that was.
            state.accounts = state.accounts.filter {
                present.contains($0.key) || FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.key).path)
            }
            try await shareKeys(remoteKeys, &state)
        }

        func localCopies() -> [String: Copy] {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            var copies: [String: Copy] = [:]
            for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix(".") {
                guard let content = NativeUsageFetcher.readAuthPayload(at: file), isShared(content) else { continue }
                copies[file.lastPathComponent] = Copy(name: file.lastPathComponent, digest: digest(content), content: content)
            }
            return copies
        }

        // MARK: Steps

        private func bring(_ local: Copy, _ remote: Copy, _ state: inout State) async throws {
            let agreed = state.accounts[local.name]
            if let agreed, agreed.local == local.digest, agreed.remote == remote.digest { return }
            guard let merged = merge(local: local.content, remote: remote.content, agreed: agreed,
                                     isHeld: isHeld(local.content), localIsRefused: isRefused(local.name)) else {
                NSLog("[Sync] %@ is another account on the server; left alone", local.name)
                state.accounts[local.name] = nil
                return
            }
            var remoteDigest = remote.digest, localDigest = local.digest
            if digest(merged.remote) != digest(remote.content) {
                // Changed meanwhile: the next pass sees the new one.
                guard let saved = try await server.save(remote.name, seen: remote.digest, content: merged.remote) else { return }
                remoteDigest = saved
                NSLog("[Sync] Sent %@ to the server", local.name)
            }
            if digest(merged.local) != local.digest {
                guard await replaceLocal(local, with: merged.local, signInChanged: merged.signIn == .remote) else { return }
                localDigest = digest(merged.local)
                NSLog("[Sync] Took %@ from the server", local.name)
            }
            state.accounts[local.name] = Agreed(remoteName: remote.name, local: localDigest, remote: remoteDigest,
                                                isOff: merged.local["disabled"] as? Bool ?? false)
        }

        private func onlyHere(_ local: Copy, serverIsKnown: Bool, _ state: inout State) async throws {
            if let agreed = state.accounts[local.name], agreed.local == local.digest {
                // Removed in the console. A server that lost everything is not a wish to remove everything.
                guard serverIsKnown else { return }
                AuthAccountLifecycle.removeFromThisMac(directory.appendingPathComponent(local.name))
                state.accounts[local.name] = nil
                NSLog("[Sync] %@ was removed on the server", local.name)
                return
            }
            guard let saved = try await server.save(local.name, seen: "", content: forServer(local.content, isHeld: isHeld(local.content))) else { return }
            state.accounts[local.name] = Agreed(remoteName: local.name, local: local.digest, remote: saved,
                                                isOff: local.content["disabled"] as? Bool ?? false)
            NSLog("[Sync] Added %@ to the server", local.name)
        }

        private func onlyThere(_ remote: Copy, _ state: inout State) {
            let file = directory.appendingPathComponent(remote.name)
            guard isPlain(remote.name), AccountCredentialIdentity.isConsistent(remote.content) else { return }
            let content = remote.content.filter { !macFields.contains($0.key) }
            let added = AccountCredentialStore.locked(directory) { () -> Bool in
                guard !FileManager.default.fileExists(atPath: file.path) else { return false }
                return (try? PrivateFile.writeJSON(content, to: file)) != nil
            } ?? false
            guard added else { return }
            AuthAccountLifecycle.allowAgain(file)
            AccountHealth.clear(remote.name)
            state.accounts[remote.name] = Agreed(remoteName: remote.name, local: digest(content), remote: remote.digest,
                                                 isOff: remote.content["disabled"] as? Bool ?? false)
            NSLog("[Sync] Added %@ from the server", remote.name)
        }

        /// The server chooses this name, so it must not lead out of the folder.
        private func isPlain(_ name: String) -> Bool {
            !name.hasPrefix(".") && name.hasSuffix(".json") && !name.contains("/") && !name.contains("\0")
        }

        private func replaceLocal(_ local: Copy, with content: [String: Any], signInChanged: Bool) async -> Bool {
            let file = directory.appendingPathComponent(local.name)
            guard AccountCredentialIdentity.isConsistent(content) else { return false }
            let flat = TokenRefreshService.flattenedAuth(local.content)
            let kind = (flat["type"] as? String)?.lowercased() ?? ""
            // A renewal under way here ends first, and then this copy is out of date.
            let written = await AccountRenewal.withLock(TokenRefreshService.lockKey(kind: kind, payload: flat), waitingUpTo: 10) { () -> Bool in
                AccountCredentialStore.locked(directory) {
                    guard let now = NativeUsageFetcher.readAuthPayload(at: file), digest(now) == local.digest else { return false }
                    return (try? PrivateFile.writeJSON(content, to: file)) != nil
                } ?? false
            } ?? false
            guard written else { return false }
            if signInChanged {
                AccountHealth.clear(local.name)
                await handOn(file, local.content, content)
            }
            return true
        }

        private func shareKeys(_ remote: Set<String>, _ state: inout State) async throws {
            guard let providerKeys else { return }
            let here = Dictionary(providerKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var refused: [String: Error] = [:]
            for (id, key) in here where !remote.contains(id) && !state.providerKeys.contains(id) {
                do {
                    try await server.addKey(key)
                    NSLog("[Sync] Added a key for %@ to the server", key.provider)
                } catch let failure as ServerAPI.Failure {
                    guard case .refused = failure else { throw failure }
                    refused[id] = failure
                }
            }
            for id in state.providerKeys where here[id] == nil && remote.contains(id) {
                let parts = id.split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                try await server.removeKey(provider: parts[0], digest: parts[1])
                NSLog("[Sync] Removed a key for %@ from the server", parts[0])
            }
            state.providerKeys = Set(here.keys).subtracting(refused.keys)
            if let first = refused.min(by: { $0.key < $1.key }) { throw first.value }
        }
    }
}

extension ServerAPI: AccountServer {
    func accounts() async throws -> (accounts: [AccountSync.Copy], providerKeys: Set<String>) {
        let answer = try await json("GET", "sync/accounts", timeout: 30)
        guard let list = answer["accounts"] as? [[String: Any]] else {
            throw Failure.refused(status: 200, message: "The server sent a list of accounts that could not be read.")
        }
        let copies = try list.map { entry -> AccountSync.Copy in
            guard let name = entry["name"] as? String, let digest = entry["digest"] as? String, let content = entry["content"] as? [String: Any] else {
                throw Failure.refused(status: 200, message: "The server sent an account that could not be read.")
            }
            return AccountSync.Copy(name: name, digest: digest, content: content)
        }
        let keys = (answer["provider_keys"] as? [[String: Any]] ?? []).compactMap { entry -> String? in
            guard let provider = entry["provider"] as? String, let digest = entry["digest"] as? String else { return nil }
            return AccountSync.keyID(provider, digest)
        }
        return (copies, Set(keys))
    }

    func save(_ name: String, seen: String, content: [String: Any]) async throws -> String? {
        do {
            let answer = try await json("PUT", "sync/accounts", body: ["name": name, "seen": seen, "content": content])
            return answer["digest"] as? String
        } catch Failure.refused(409, _) {
            return nil
        }
    }

    func remove(_ name: String) async throws {
        do { try await call("DELETE", "auth-files", query: ["name": name]) }
        catch Failure.refused(404, _) {}
    }

    func addKey(_ provider: AccountSync.ProviderKey) async throws {
        var body = provider.definition
        body["name"] = provider.provider
        body["api-key"] = provider.key
        try await call("POST", "sync/provider-keys", body: body)
    }

    func removeKey(provider: String, digest: String) async throws {
        try await call("DELETE", "sync/provider-keys", body: ["provider": provider, "digest": digest])
    }
}

/// Runs the passes, one at a time.
actor AccountSyncRunner {
    static let shared = AccountSyncRunner()

    private var isRunning = false
    private var isWanted = false
    private var loop: Task<Void, Never>?
    private static let interval: TimeInterval = 60

    /// Every minute, for what the server renewed.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.run()
                try? await Task.sleep(nanoseconds: UInt64(Self.interval * 1_000_000_000))
            }
        }
    }

    func run() async {
        isWanted = true
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        while isWanted {
            isWanted = false
            await pass()
        }
    }

    private func pass() async {
        let remote = RemoteServer.shared
        guard let connection = remote.route else { return }
        let directory = TokenRefreshService.liveAuthDirectory
        let pass = AccountSync.Pass(
            directory: directory, server: ServerAPI(connection: connection),
            providerKeys: AccountSync.savedProviderKeys(in: directory),
            handOn: { await TokenRefreshService.handOn($0, before: $1, after: $2) },
            isHeld: { TokenRefreshService.claudeCodeRenews($0) }
        )
        var state = AccountSync.State.load()
        var problem: String?
        do { try await pass.run(&state) }
        catch { problem = error.localizedDescription }
        // Disconnected while this ran: nothing may be written for a server that was forgotten.
        guard remote.isConfigured, ServerConnection.load() == connection else { return }
        // Also after a failure, for the accounts that were done before it.
        do { try state.save() } catch { problem = problem ?? error.localizedDescription }
        remote.share(state.sharedAccounts)
        remote.synced(problem)
        if let problem { NSLog("[Sync] %@", problem) }
    }
}

extension AccountSync {
    /// The keys saved in the app, with their providers as the running configuration describes them.
    /// Nil when one of them cannot be read or its provider is not known right now.
    static func savedProviderKeys(in directory: URL) -> [ProviderKey]? {
        guard let runtime = ConsoleSettings.loadRuntime(directory.appendingPathComponent("merged-config.yaml")),
              (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) != nil else { return nil }
        var definitions: [String: [String: Any]] = [:]
        for entry in runtime["openai-compatibility"] as? [[String: Any]] ?? [] {
            guard let name = entry["name"] as? String else { continue }
            definitions[name.lowercased()] = entry.filter { ["base-url", "models", "headers"].contains($0.key) }
        }
        let saved = CustomProviderCredentialStore(directoryURL: directory).loadAll()
        guard saved.issues.isEmpty else { return nil }
        var keys: [ProviderKey] = []
        for record in saved.records where !record.isDisabled {
            // The key that comes with OpenCode's own login ends with it, and only this Mac can renew that.
            if record.providerID == ProviderCatalog.openCodeGoProviderName, !OpenCodeConsoleSession.isStandaloneAPIKey(record.apiKey) { continue }
            guard let definition = definitions[record.providerID.lowercased()] else { return nil }
            keys.append(ProviderKey(provider: record.providerID, key: record.apiKey, definition: definition))
        }
        return keys
    }
}
