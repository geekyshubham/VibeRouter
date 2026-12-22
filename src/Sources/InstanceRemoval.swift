import Foundation

/// Deleting an instance: what goes with it, and the deletion itself.
extension AppInstanceManager {
    struct DeletionPlan: Equatable {
        /// Nil when the folder is not one VibeRouter made, or another instance uses it too.
        let folder: URL?
        let sizeInBytes: Int64
        let keychainItem: Bool
        let isRunning: Bool

        /// For the confirmation.
        var summary: String {
            if isRunning { return "Stop this copy before you delete it." }
            guard folder != nil else { return "It leaves the list. Its folder stays where it is." }
            let size = ByteCountFormatter.string(fromByteCount: sizeInBytes, countStyle: .file)
            return "Its folder (\(size)) holds its chats and settings\(keychainItem ? ", and its saved login is in the Keychain" : ""). If you delete them too, you can't undo it."
        }
    }

    /// Everything VibeRouter creates for instances lives here. Nothing outside is ever deleted.
    static var instancesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/VibeRouter/instances")
    }

    static func deletionPlan(for instance: ManagedAppInstance) -> DeletionPlan {
        let folder = ownedFolder(of: instance, others: load().filter { $0.id != instance.id }, root: instancesDirectory)
        return DeletionPlan(folder: folder, sizeInBytes: folder.map(size) ?? 0, keychainItem: keychainItem(of: instance) != nil,
                            isRunning: isRunning(instance))
    }

    /// The instance's folder when VibeRouter made it for this instance alone.
    static func ownedFolder(of instance: ManagedAppInstance, others: [ManagedAppInstance], root: URL) -> URL? {
        guard !instance.userDataDir.isEmpty else { return nil }
        func resolved(_ url: URL) -> [String] { url.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        let folder = URL(fileURLWithPath: instance.userDataDir)
        let mine = resolved(folder), base = resolved(root)
        // <root>/<provider>/<instance>: never the root itself or a whole provider's folder.
        guard mine.count == base.count + 2, mine.starts(with: base),
              !others.contains(where: { let theirs = resolved(URL(fileURLWithPath: $0.userDataDir)); return theirs.starts(with: mine) || mine.starts(with: theirs) }),
              FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder
    }

    /// Remove an instance from the list, and with `removingData` its folder and Keychain item too.
    /// Ask first, with `deletionPlan(for:).summary`. Returns what to tell the user when it did not work.
    static func delete(_ instance: ManagedAppInstance, removingData: Bool = false) -> String? {
        if removingData, isRunning(instance) { return "\(instance.name) is running. Stop it, then delete it." }
        // Hand the instance's newest login back first; once the instance is gone VibeRouter
        // renews the account again and needs that token.
        if instance.serviceType == .claude, surface(of: instance) == .terminal {
            switch InstanceSessions.claudeSession(home: .init(configDir: URL(fileURLWithPath: instance.userDataDir)),
                                                  waitingUpTo: 10, fresh: true) {
            case .signedIn(let session): InstanceSessions.reclaimClaudeSession(session, authDirectory: authDirectory)
            case .unreadable where removingData:
                return "This instance's login could not be read from the Keychain, so nothing was deleted. Unlock the Keychain, then try again."
            case .signedOut, .unreadable: break
            }
        }
        if instance.serviceType == .codex,
           let session = InstanceSessions.codexPayload(home: URL(fileURLWithPath: instance.userDataDir)) {
            reclaimCodexSession(session)
        }
        let others = load().filter { $0.id != instance.id }
        if removingData {
            if let item = keychainItem(of: instance), !NativeKeychain.delete(service: item.service, account: item.account) {
                return "This instance's login could not be removed from the Keychain, so nothing was deleted. Unlock the Keychain, then try again."
            }
            if let folder = ownedFolder(of: instance, others: others, root: instancesDirectory) {
                do { try FileManager.default.removeItem(at: folder) }
                catch { return "The instance's folder could not be deleted: \(error.localizedDescription)" }
            }
        }
        return save(others) ? nil : "The list of instances could not be saved. Try again."
    }

    private static func keychainItem(of instance: ManagedAppInstance) -> (service: String, account: String)? {
        guard !instance.userDataDir.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: instance.userDataDir)
        switch instance.serviceType {
        case .claude where surface(of: instance) == .terminal:
            let service = InstanceSessions.ClaudeHome(configDir: folder).keychainService
            return NativeKeychain.read(service: service, waitingUpTo: 5).status == errSecItemNotFound ? nil : (service, NSUserName())
        case .codex:
            let account = CodexWorkspaceCredentials.keychainAccountName(codexHome: folder)
            return NativeKeychain.read(service: CodexWorkspaceCredentials.keychainService, account: account).status == errSecItemNotFound
                ? nil : (CodexWorkspaceCredentials.keychainService, account)
        default: return nil
        }
    }

    private static func size(_ folder: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        return (files?.allObjects as? [URL] ?? []).reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
    }
}
