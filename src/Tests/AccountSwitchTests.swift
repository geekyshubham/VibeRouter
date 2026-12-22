import SQLite3
import XCTest
@testable import CLIProxyMenuBar

/// What a switch closes, what it writes into other tools, and what a removal takes with it.
final class AccountSwitchTests: XCTestCase {
    // MARK: - What closes

    private func process(_ pid: pid_t, parent: pid_t = 1, _ path: String, _ arguments: [String] = [], _ environment: [String: String] = [:]) -> RunningProcess {
        RunningProcess(pid: pid, parent: parent, path: path, arguments: arguments.isEmpty ? [path] : arguments, environment: environment)
    }

    func testRunningSessionsAreCountedOnceAndIsolatedOnesApart() {
        let app = "/Applications/Codex.app/Contents/MacOS/Codex"
        let processes = [
            process(10, app),
            process(11, parent: 10, "/Applications/Codex.app/Contents/Resources/codex", ["codex", "app-server"]),
            process(20, "/opt/homebrew/bin/codex", ["codex"]),
            process(21, parent: 20, "/opt/homebrew/bin/codex", ["codex", "exec"]),
            process(30, "/usr/local/bin/node", ["node", "/usr/local/bin/codex"]),
            process(40, "/opt/homebrew/bin/codex", ["codex"], ["CODEX_HOME": "/Users/example/instance"]),
            process(41, "/opt/homebrew/bin/codex", ["codex"], ["CODEX_HOME": "/Users/example/.codex"]),
            process(50, app, [app, "--user-data-dir=/Users/example/copy"]),
            process(60, "/usr/bin/vim", ["vim", "codex"]),
        ]
        let count = RunningProcess.count(.codex, bundleIDs: ["com.openai.codex"], in: processes, home: "/Users/example") {
            $0.hasSuffix("Codex.app") ? "com.openai.codex" : nil
        }
        XCTAssertEqual(count.main, 3)
        XCTAssertEqual(count.isolated, 2)
        XCTAssertEqual(process(1, "/Users/example/.local/share/claude/versions/2.1.0", ["claude"]).toolName, "claude")
    }

    func testTheKernelsArgumentBlockIsParsed() {
        var block: [UInt8] = [2, 0, 0, 0]
        for text in ["/bin/tool", "", "", "tool", "--flag", "A=1", "B=x=y", ""] { block += Array(text.utf8) + [0] }
        let parsed = RunningProcess.parse(block)
        XCTAssertEqual(parsed.path, "/bin/tool")
        XCTAssertEqual(parsed.arguments, ["tool", "--flag"])
        XCTAssertEqual(parsed.environment, ["A": "1", "B": "x=y"])
        XCTAssertTrue(RunningProcess.all().contains { $0.pid == getpid() })
    }

    func testTheConfirmationSaysOnlyWhatCloses() {
        XCTAssertNil(SwitchImpact(appName: "Claude", appIsRunning: false, runningSessions: 3, isolatedSessions: 0).summary)
        XCTAssertNil(SwitchImpact(appName: nil, appIsRunning: false, runningSessions: 1, isolatedSessions: 0).summary)
        XCTAssertNil(SwitchImpact(appName: "Claude", appIsRunning: true, runningSessions: 0, isolatedSessions: 0, willRestartApp: false).summary)
        XCTAssertEqual(SwitchImpact(appName: "Claude", appIsRunning: true, runningSessions: 0, isolatedSessions: 1).summary, "Claude will close and open again.")
        XCTAssertEqual(SwitchImpact(appName: "Codex", appIsRunning: true, runningSessions: 2, isolatedSessions: 0).summary,
                       "Codex will close and open again. Your 2 terminal sessions stay open and use the new account after you restart them.")
    }

    /// Nothing in the switching code may signal or force-quit anything.
    func testSwitchingNeverSignalsAProcess() throws {
        let candidates = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources"),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("src/Sources")]
        guard let sources = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { throw XCTSkip("Run from the repository to read the sources.") }
        for name in ["NativeSessionManager.swift", "DesktopApp.swift", "AntigravityAutoRouter.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for banned in ["kill(", "forceTerminate", "SIGKILL", "pkill", "killall"] { XCTAssertFalse(text.contains(banned), "\(name): \(banned)") }
        }
    }

    // MARK: - Suggesting an Antigravity account

    func testASuggestionComesOncePerResetPeriod() throws {
        let suite = "viberouter-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = AuthAccount(id: "a.json", email: "a@example.com", login: nil, type: .antigravity, expired: nil,
                                  filePath: URL(fileURLWithPath: "/tmp/a.json"), isDisabled: false)
        let now = Date()
        let used = ProviderUsageSnapshot(id: "a", providerID: "antigravity",
                                         windows: [RateWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(7200), label: "Claude")])
        func suggest(_ offset: TimeInterval) -> Bool {
            AntigravityAutoRouter.shouldSuggest(leaving: account, snapshot: used, threshold: 95, now: now.addingTimeInterval(offset), defaults: defaults)
        }
        XCTAssertTrue(suggest(0))
        XCTAssertFalse(suggest(60))
        XCTAssertFalse(suggest(7100))
        XCTAssertTrue(suggest(7300), "a new period may be suggested again")
    }

    // MARK: - Writing into other tools

    func testCursorsLoginIsReplacedAsAWhole() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let database = store.root.appendingPathComponent("state.vscdb")
        try VscdbStore.writeStrings(dbURL: database, ["cursorAuth/accessToken": "a", "cursorAuth/refreshToken": "a-rt",
                                                      "cursorAuth/stripeMembershipType": "ultra", "other": "kept"])
        let rows = try XCTUnwrap(CursorState.rows(for: ["access_token": "b", "email": "b@example.com"]))
        try VscdbStore.writeStrings(dbURL: database, rows)
        XCTAssertEqual(VscdbStore.readString(dbURL: database, key: "cursorAuth/accessToken"), "b")
        XCTAssertNil(VscdbStore.readString(dbURL: database, key: "cursorAuth/refreshToken"), "the previous account's token must not stay")
        XCTAssertNil(VscdbStore.readString(dbURL: database, key: "cursorAuth/stripeMembershipType"))
        XCTAssertEqual(VscdbStore.readString(dbURL: database, key: "other"), "kept")

        // A row that is refused halfway leaves every other row as it was.
        var db: OpaquePointer?
        sqlite3_open(database.path, &db)
        sqlite3_exec(db, "CREATE TRIGGER refuse BEFORE UPDATE ON ItemTable WHEN new.key = 'cursorAuth/cachedEmail' BEGIN SELECT RAISE(ABORT, 'no'); END", nil, nil, nil)
        sqlite3_close(db)
        XCTAssertNil(try? VscdbStore.writeStrings(dbURL: database, XCTUnwrap(CursorState.rows(for: ["access_token": "c", "email": "c@example.com"]))))
        XCTAssertEqual(VscdbStore.readString(dbURL: database, key: "cursorAuth/accessToken"), "b")
    }

    func testCodexKeepsUnknownKeysAndUsesTheChatGPTLogin() {
        let existing: [String: Any] = ["auth_mode": "apikey", "OPENAI_API_KEY": "sk-kept", "agent_identity": ["id": 1], "access_token": "stale",
                                       "tokens": ["access_token": "a", "refresh_token": "a-rt", "extra": true]]
        let file = CodexWorkspaceCredentials.authFile(existing: existing, tokens: ["access_token": "b", "refresh_token": "b-rt", "account_id": "seat"])
        XCTAssertEqual(file["auth_mode"] as? String, "chatgpt")
        XCTAssertEqual(file["OPENAI_API_KEY"] as? String, "sk-kept")
        XCTAssertNotNil(file["agent_identity"])
        XCTAssertNil(file["access_token"])
        XCTAssertEqual((file["tokens"] as? [String: Any])?["refresh_token"] as? String, "b-rt")
    }

    func testALoginTooLargeForTheKeychainToolIsRefused() throws {
        let small = Data("{\"claudeAiOauth\":{}}".utf8), large = Data(repeating: 0x61, count: 3000), huge = Data(repeating: 0x61, count: 6000)
        let command = { NativeKeychain.SecurityTool.addCommand($0, service: "s", account: "a").map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertTrue(try XCTUnwrap(command(small)).contains(" -X "))
        XCTAssertTrue(try XCTUnwrap(command(large)).contains(" -w "), "hex would be cut short")
        XCTAssertNil(command(huge))
        XCTAssertTrue(try XCTUnwrap(command(large)).count < 4096)
    }

    func testSharedLoginsStayInStepWithOtherTools() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let claims: [String: Any] = ["https://api.openai.com/auth": ["chatgpt_account_id": "seat", "chatgpt_user_id": "user"],
                                     "https://api.openai.com/profile": ["email": "a@example.com"]]
        let old = TemporaryAccounts.token(claims, expiresIn: 60), new = TemporaryAccounts.token(claims, expiresIn: 7200)
        let rtOld = "rt-old-" + UUID().uuidString, rtTool = "rt-tool-" + UUID().uuidString
        let file = try store.write(["type": "codex", "email": "a@example.com", "access_token": old, "refresh_token": rtOld, "account_id": "seat"], "auth/codex-a.json")
        let openCode = try store.write(["openai": ["type": "oauth", "access": new, "refresh": rtTool, "expires": 1, "accountId": "seat"],
                                        "anthropic": ["type": "api", "key": "kept"]], ".local/share/opencode/auth.json")
        let copies = ToolLoginSync.copies(kind: "codex", home: store.root)
        let pulled = await ToolLoginSync.pull(onto: file, kind: "codex", copies: copies)
        XCTAssertTrue(pulled)
        XCTAssertEqual(try store.read(file)["refresh_token"] as? String, rtTool)

        let newest = TemporaryAccounts.token(claims, expiresIn: 9000)
        let renewed: [String: Any] = ["type": "codex", "email": "a@example.com", "access_token": newest, "refresh_token": "rt-newest", "account_id": "seat"]
        ToolLoginSync.push(kind: "codex", oldRefresh: rtTool, updated: renewed, copies: copies)
        let saved = try store.read(openCode)
        XCTAssertEqual((saved["openai"] as? [String: Any])?["refresh"] as? String, "rt-newest")
        XCTAssertEqual((saved["openai"] as? [String: Any])?["type"] as? String, "oauth")
        XCTAssertNotNil(saved["anthropic"])
        // Another person's login in the tool is never touched.
        ToolLoginSync.push(kind: "codex", oldRefresh: "rt-unrelated", updated: renewed.merging(["refresh_token": "wrong"]) { _, new in new }, copies: copies)
        XCTAssertEqual((try store.read(openCode)["openai"] as? [String: Any])?["refresh"] as? String, "rt-newest")
    }

    func testAnUnknownLoginIsSavedBeforeASwitchButNotARemovedOne() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let native: [String: Any] = ["type": "claude", "email": "a@example.com", "access_token": "at", "refresh_token": "rt"]
        XCTAssertTrue(ConfiguredAccountImporter.isUnsaved(native, type: .claude, authDirectory: store.auth))
        let file = try AccountCredentialStore.save(native, in: store.auth)
        XCTAssertFalse(ConfiguredAccountImporter.isUnsaved(native, type: .claude, authDirectory: store.auth))
        AuthAccountLifecycle.deleteAccountCompletely(AuthAccount(id: file.lastPathComponent, email: "a@example.com", login: nil, type: .claude,
                                                                 expired: nil, filePath: file, isDisabled: false), authDirectory: store.auth)
        XCTAssertFalse(ConfiguredAccountImporter.isUnsaved(native, type: .claude, authDirectory: store.auth))
    }

    // MARK: - Removing

    func testRemovingOneOrganisationKeepsTheOtherOnTheSameAddress() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        func login(_ organization: String) -> [String: Any] {
            ["type": "claude", "email": "a@example.com", "access_token": "at-" + organization, "refresh_token": "rt-" + organization,
             "account_uuid": "user-a", "organization_uuid": organization]
        }
        func account(_ file: URL) -> AuthAccount {
            AuthAccount(id: file.lastPathComponent, email: "a@example.com", login: nil, type: .claude, expired: nil, filePath: file, isDisabled: false)
        }
        let one = try AccountCredentialStore.save(login("org-1"), in: store.auth), two = try AccountCredentialStore.save(login("org-2"), in: store.auth)
        XCTAssertNotEqual(AuthAccountLifecycle.seatKey(for: account(one)), AuthAccountLifecycle.seatKey(for: account(two)))
        AuthAccountLifecycle.deleteAccountCompletely(account(one), authDirectory: store.auth)
        XCTAssertTrue(FileManager.default.fileExists(atPath: two.path))
        XCTAssertFalse(ConfiguredAccountImporter.isUnsaved(login("org-1"), type: .claude, authDirectory: store.auth), "removed on purpose")
        XCTAssertTrue(ConfiguredAccountImporter.isUnsaved(login("org-3"), type: .claude, authDirectory: store.auth))
    }

    func testARemovedCodexSeatIsRememberedWhateverItsFileIsCalled() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let file = try store.write(["type": "codex", "email": "a@example.com", "access_token": "at", "account_id": "seat"], "auth/codex-a.json")
        AuthAccountLifecycle.deleteAccountCompletely(AuthAccount(id: "codex-a.json", email: "a@example.com", login: nil, type: .codex, expired: nil,
                                                                 filePath: file, isDisabled: false), authDirectory: store.auth)
        XCTAssertTrue(AuthAccountLifecycle.isTombstoned(AuthAccountLifecycle.seatKey(accountID: "seat", email: "a@example.com"), authDirectory: store.auth))
    }

    func testRemovingAnAccountTakesItsCopiesAlong() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let record: [String: Any] = ["type": "claude", "email": "a@example.com", "access_token": "at", "refresh_token": "rt-remove", "account_uuid": "user-a"]
        let file = try store.write(record, "auth/claude-a.json")
        try store.write(record, "auth/claude-a.json.viberouter-bak")
        let native = try store.write(["claudeAiOauth": ["accessToken": "at"]], ".claude/.credentials.json.viberouter-bak")
        AccountHealth.markNeedsSignIn("claude-a.json", reason: "ended")
        AccountRenewal.consume(kind: "claude", token: "rt-remove", replacement: ["access_token": "at-2"])
        let account = AuthAccount(id: "claude-a.json", email: "a@example.com", login: nil, type: .claude, expired: nil, filePath: file, isDisabled: false)
        AuthAccountLifecycle.deleteAccountCompletely(account, authDirectory: store.auth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".viberouter-bak"))
        XCTAssertNil(AccountHealth.needsSignInReason("claude-a.json"))
        XCTAssertNil(AccountRenewal.unsaved(kind: "claude", token: "rt-remove"))

        let vault = store.root.appendingPathComponent("vault")
        try store.write([:], "vault/user-a.json")
        let desktop = ClaudeDesktopSession(appSupport: store.root.appendingPathComponent("Claude"), vault: vault)
        AuthAccountLifecycle.forgetCopies(of: [record], files: [file], authDirectory: store.auth, home: store.root, desktop: desktop)
        XCTAssertFalse(FileManager.default.fileExists(atPath: native.path))
        XCTAssertNil(desktop.savedSnapshot(for: "user-a"))
    }

    func testOnlyOldBackupsOfGoneAccountsAreCleaned() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        func backup(_ email: String, _ name: String, days: Double) throws -> URL {
            let url = try store.write(["type": "claude", "email": email, "access_token": "at-" + name], "auth/\(name).json.viberouter-bak")
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86400)], ofItemAtPath: url.path)
            return url
        }
        try store.write(["type": "claude", "email": "live@example.com", "access_token": "at"], "auth/claude-live.json")
        let gone = try backup("gone@example.com", "gone", days: 40)
        let recent = try backup("gone@example.com", "recent", days: 10)
        let live = try backup("live@example.com", "renamed", days: 40)
        XCTAssertEqual(AuthAccountLifecycle.removeOrphanedBackups(in: store.auth).map(\.lastPathComponent), [gone.lastPathComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    }

    func testOnlyPublishedSignOutEndpointsAreCalled() throws {
        let codex = try XCTUnwrap(AuthAccountLifecycle.revocationRequest(for: ["type": "codex", "refresh_token": "rt+1&x"]))
        XCTAssertEqual(codex.url?.host, "auth.openai.com")
        XCTAssertTrue(String(decoding: codex.httpBody ?? Data(), as: UTF8.self).contains("token=rt%2B1%26x"))
        XCTAssertEqual(AuthAccountLifecycle.revocationRequest(for: ["type": "xai", "refresh_token": "rt"])?.url?.host, "auth.x.ai")
        XCTAssertEqual(AuthAccountLifecycle.revocationRequest(for: ["type": "gemini", "token": ["refresh_token": "rt"]])?.url?.host, "oauth2.googleapis.com")
        for kind in ["claude", "kiro", "cursor", "kimi"] { XCTAssertNil(AuthAccountLifecycle.revocationRequest(for: ["type": kind, "refresh_token": "rt"]), kind) }
    }

    func testOnlyAnInstancesOwnFolderIsDeleted() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let root = store.root.appendingPathComponent("instances")
        func instance(_ path: String) throws -> ManagedAppInstance {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return ManagedAppInstance.make(name: "i", provider: .codex, userDataDir: url)
        }
        let mine = try instance("codex/one"), other = try instance("codex/two")
        XCTAssertNotNil(AppInstanceManager.ownedFolder(of: mine, others: [other], root: root))
        XCTAssertNil(AppInstanceManager.ownedFolder(of: mine, others: [try instance("codex/one")], root: root), "shared with another instance")
        XCTAssertNil(AppInstanceManager.ownedFolder(of: try instance("codex"), others: [], root: root), "a provider's whole folder")
        XCTAssertNil(AppInstanceManager.ownedFolder(of: try instance(store.root.path + "/elsewhere"), others: [], root: root), "a folder the user chose")
        let link = root.appendingPathComponent("codex/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.root.appendingPathComponent("elsewhere"))
        XCTAssertNil(AppInstanceManager.ownedFolder(of: ManagedAppInstance.make(name: "l", provider: .codex, userDataDir: link), others: [], root: root))
    }
}
