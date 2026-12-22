import XCTest
@testable import CLIProxyMenuBar

final class UninstallerTests: XCTestCase {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("uninstall-" + UUID().uuidString)
        let instance = home.appendingPathComponent("Library/Application Support/VibeRouter/instances/claude/one").path
        for (path, text) in [
            ".cli-proxy-api/claude-dev@example.com.json": #"{"type": "claude"}"#,
            ".cli-proxy-api/claude-dev@example.com.json.viberouter-bak": "{}",
            ".cli-proxy-api/config.yaml": "theirs",
            ".cli-proxy-api/notes.json": "{}",
            // CLIProxyAPI, which wrote config.yaml, logs here as well.
            ".cli-proxy-api/logs/main.log": "x",
            ".cli-proxy-api/merged-config.yaml": "x",
            ".cli-proxy-api/management-key.txt": "x",
            "Library/Application Support/VibeRouter/usage-daily.json": "{}",
            "Library/Application Support/VibeRouter/instances/claude/one/.claude.json": "{}",
            "Library/Application Support/VibeProxy/usage-daily.json": "{}",
            "Library/Preferences/com.viberouter.app.plist": "x",
            "Library/Preferences/com.vibeproxy.app.plist": "x",
            "Library/Logs/VibeRouter/viberouter.log": "x",
            ".claude-viberouter/projects/chat.jsonl": "x",
            ".claude/projects/chat.jsonl": "x",
            ".codex/auth.json": "{}",
            ".codex/auth.json.viberouter-bak": "{}",
            ".codex/auth.json.vibeproxy-bak": "{}",
        ] {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let record = ManagedAppInstance(id: "one", name: "One", provider: ServiceType.claude.rawValue, userDataDir: instance,
                                        boundAccountFile: nil, extraArgs: [], createdAt: Date())
        try JSONEncoder().encode([record])
            .write(to: home.appendingPathComponent("Library/Application Support/VibeRouter/app-instances.json"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(".local/bin/viberouter").path,
                                                   withDestinationPath: "/Applications/VibeRouter.app/Contents/MacOS/viberouter")
        return home
    }

    private func remaining(_ home: URL) -> Set<String> {
        let files = FileManager.default.enumerator(atPath: home.path)?.allObjects as? [String] ?? []
        return Set(files.filter {
            let type = (try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent($0).path))?[.type] as? FileAttributeType
            return type != .typeDirectory
        })
    }

    private let theirs: Set<String> = [
        ".cli-proxy-api/config.yaml", ".cli-proxy-api/notes.json", ".cli-proxy-api/logs/main.log", "Library/Application Support/VibeProxy/usage-daily.json",
        "Library/Preferences/com.vibeproxy.app.plist", ".claude/projects/chat.jsonl", ".codex/auth.json", ".codex/auth.json.vibeproxy-bak",
    ]

    func testUninstallKeepsAccountsUnlessChosenAndNeverTouchesOtherProducts() throws {
        let account = ".cli-proxy-api/claude-dev@example.com.json"
        for deleteAccounts in [false, true] {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            _ = try CLIHarnessAutoconfigure.autoconfigure(.openCode, proxyPort: 8317, home: home, catalog: [["id": "gpt-6.1-sol"]])
            var uninstaller = Uninstaller(home: home, sharesAccountFolder: false)
            uninstaller.choices.deleteAccounts = deleteAccounts
            uninstaller.choices.deleteChats = true
            XCTAssertEqual(uninstaller.connectedTools, [.openCode])
            XCTAssertEqual(uninstaller.kept().count, deleteAccounts ? 1 : 2)
            var reclaimed = 0
            var keychain: [String] = []
            let problems = uninstaller.remove(reclaim: { _ in reclaimed += 1 }, deleteKeychainItem: { keychain.append($0.service) })
            XCTAssertEqual(problems, [])
            let accounts: Set<String> = deleteAccounts ? [] : [account, account + ".viberouter-bak"]
            XCTAssertEqual(remaining(home), theirs.union(accounts).union([".config/opencode/opencode.json"]))
            // A copy's newer sign-in goes back to the saved account only when that account stays.
            XCTAssertEqual(reclaimed, deleteAccounts ? 0 : 1)
            // Only items with a folder suffix, never the main sign-in of Claude Code.
            XCTAssertEqual(keychain.count, 2)
            XCTAssertTrue(keychain.allSatisfy { $0.hasPrefix("Claude Code-credentials-") })
        }
    }

    func testChatsAndCopiesCanStayAndAreListed() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        var uninstaller = Uninstaller(home: home, sharesAccountFolder: true)
        XCTAssertFalse(uninstaller.choices.deleteChats)
        XCTAssertEqual(uninstaller.kept().count, 4)
        XCTAssertEqual(uninstaller.remove(reclaim: { _ in }, deleteKeychainItem: { _ in XCTFail("Kept copies need their sign-in") }), [])
        let left = remaining(home)
        for path in ["Library/Application Support/VibeRouter/instances/claude/one/.claude.json",
                     "Library/Application Support/VibeRouter/app-instances.json", ".claude-viberouter/projects/chat.jsonl",
                     // VibeProxy runs from this file when it is installed.
                     ".cli-proxy-api/merged-config.yaml"] { XCTAssertTrue(left.contains(path), path) }
        XCTAssertFalse(left.contains("Library/Application Support/VibeRouter/usage-daily.json"))
    }

    func testWhatTheAppSavesWhileQuittingIsSweptAndKeptThingsAreNot() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        // Only the file part is run: `defaults` here would reach the real preferences.
        let bin = home.appendingPathComponent("stubs")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: bin.appendingPathComponent("defaults"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("defaults").path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = Uninstaller(home: home, sharesAccountFolder: false).sweepArguments(waitingFor: 999_999)
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        let left = remaining(home)
        XCTAssertTrue(left.isSuperset(of: theirs))
        XCTAssertTrue(left.contains("Library/Application Support/VibeRouter/instances/claude/one/.claude.json"))
        XCTAssertTrue(left.contains(".cli-proxy-api/claude-dev@example.com.json"))
        XCTAssertFalse(left.contains("Library/Application Support/VibeRouter/usage-daily.json"))
        XCTAssertFalse(left.contains("Library/Logs/VibeRouter/viberouter.log"))
        XCTAssertFalse(left.contains(".cli-proxy-api/management-key.txt"))
    }

    func testACommandOfTheSameNameThatIsNotOursStays() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let link = home.appendingPathComponent(".local/bin/viberouter")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/opt/other/viberouter")
        XCTAssertFalse(Uninstaller(home: home, sharesAccountFolder: false).items().contains { $0.paths.contains(link) })
    }
}
