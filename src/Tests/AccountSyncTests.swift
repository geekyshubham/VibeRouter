import XCTest
@testable import CLIProxyMenuBar

/// Two folders of accounts that have to end up the same. Every token here is made up.
final class AccountSyncTests: XCTestCase {
    private final class FakeServer: AccountServer {
        var files: [String: [String: Any]] = [:]
        var keys: Set<String> = []
        var saves: [String] = []
        /// Changes an account right before it is saved, as a renewal on the server would.
        var race: (() -> Void)?

        func accounts() async throws -> (accounts: [AccountSync.Copy], providerKeys: Set<String>) {
            (files.map { AccountSync.Copy(name: $0.key, digest: "r" + AccountSync.digest($0.value), content: $0.value) }, keys)
        }

        func save(_ name: String, seen: String, content: [String: Any]) async throws -> String? {
            race?()
            race = nil
            guard (files[name].map { "r" + AccountSync.digest($0) } ?? "") == seen else { return nil }
            files[name] = content
            saves.append(name)
            return "r" + AccountSync.digest(content)
        }

        func remove(_ name: String) async throws { files[name] = nil }
        func addKey(_ provider: AccountSync.ProviderKey) async throws { keys.insert(provider.id) }
        func removeKey(provider: String, digest: String) async throws { keys.remove(AccountSync.keyID(provider, digest)) }
    }

    private var root = URL(fileURLWithPath: "/")
    private var folder: URL { root.appendingPathComponent("accounts") }
    private var server = FakeServer()
    private var state = AccountSync.State()
    private var before: (URL, URL, URL)?

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        before = (ServerConnection.folder, AccountRenewal.directory, AccountHealth.storeURL)
        ServerConnection.folder = root.appendingPathComponent("server")
        AccountRenewal.directory = root.appendingPathComponent("renewal")
        AccountHealth.storeURL = root.appendingPathComponent("health.json")
        server = FakeServer()
        state = AccountSync.State()
    }

    override func tearDown() {
        if let before { (ServerConnection.folder, AccountRenewal.directory, AccountHealth.storeURL) = before }
        try? FileManager.default.removeItem(at: root)
    }

    private func account(_ email: String, _ token: String, endsIn hours: Double = 1, refresh: String? = "refresh", type: String = "antigravity",
                         _ extra: [String: Any] = [:]) -> [String: Any] {
        var out: [String: Any] = ["type": type, "email": email, "access_token": token,
                                  "expired": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_800_000_000 + hours * 3600))]
        out["refresh_token"] = refresh
        return out.merging(extra) { $1 }
    }

    private func put(_ name: String, _ content: [String: Any]) throws { try PrivateFile.writeJSON(content, to: folder.appendingPathComponent(name)) }
    private func here(_ name: String) -> [String: Any]? { NativeUsageFetcher.readAuthPayload(at: folder.appendingPathComponent(name)) }

    private func sync(keys: [AccountSync.ProviderKey]? = nil, isHeld: @escaping ([String: Any]) -> Bool = { _ in false }) async throws {
        var pass = AccountSync.Pass(directory: folder, server: server, providerKeys: keys)
        pass.isHeld = isHeld
        pass.isRefused = { _ in false }
        try await pass.run(&state)
    }

    // MARK: - Adding and renewing

    func testAccountsAreAddedInBothPlaces() async throws {
        try put("a.json", account("a@example.com", "a1"))
        try put("copilot.json", ["type": "github-copilot", "access_token": "c"])
        server.files["b.json"] = account("b@example.com", "b1")
        try await sync()
        XCTAssertEqual(server.files["a.json"]?["access_token"] as? String, "a1")
        XCTAssertEqual(here("b.json")?["access_token"] as? String, "b1")
        XCTAssertNil(server.files["copilot.json"], "the server cannot use it")
        XCTAssertEqual(state.sharedAccounts, ["a.json", "b.json"])

        server.saves = []
        try await sync()
        XCTAssertEqual(server.saves, [], "nothing changed, so nothing is sent")
    }

    func testTheNewerSignInWinsOnEitherSide() async throws {
        try put("a.json", account("a@example.com", "new", endsIn: 2, refresh: "r-new"))
        server.files["a.json"] = account("a@example.com", "old", refresh: "r-old", ["nickname": "Work", "priority": 3])
        try put("b.json", account("b@example.com", "old", refresh: "r-old"))
        server.files["b.json"] = account("b@example.com", "new", endsIn: 2, refresh: "r-new")
        try await sync()
        for side in [server.files["a.json"], here("a.json"), server.files["b.json"], here("b.json")] {
            XCTAssertEqual(side?["access_token"] as? String, "new")
            XCTAssertEqual(side?["refresh_token"] as? String, "r-new", "a token is never mixed with another one's refresh token")
        }
        XCTAssertEqual(server.files["a.json"]?["nickname"] as? String, "Work", "settings of the console stay")
        XCTAssertEqual(here("a.json")?["priority"] as? Int, 3)
    }

    func testARenewalOnTheServerMeanwhileIsNotLost() async throws {
        try put("a.json", account("a@example.com", "mac", endsIn: 2))
        server.files["a.json"] = account("a@example.com", "old")
        server.race = { [server, self] in server.files["a.json"] = self.account("a@example.com", "renewed", endsIn: 3) }
        try await sync()
        XCTAssertEqual(server.files["a.json"]?["access_token"] as? String, "renewed")
        try await sync()
        XCTAssertEqual(here("a.json")?["access_token"] as? String, "renewed")
    }

    func testTheSameAccountUnderAnotherNameIsNotAddedTwice() async throws {
        try put("mac-name.json", account("a@example.com", "a2", endsIn: 2))
        server.files["server-name.json"] = account("a@example.com", "a1")
        try await sync()
        XCTAssertEqual(Array(server.files.keys), ["server-name.json"])
        XCTAssertEqual(server.files["server-name.json"]?["access_token"] as? String, "a2")
        XCTAssertNil(here("server-name.json"))
        XCTAssertEqual(state.accounts["mac-name.json"]?.remoteName, "server-name.json")
    }

    func testAnotherAccountUnderTheSameNameIsLeftAlone() async throws {
        try put("a.json", account("a@example.com", "mac", endsIn: 2))
        server.files["a.json"] = account("someone@example.com", "server")
        try await sync()
        XCTAssertEqual(server.files["a.json"]?["access_token"] as? String, "server")
        XCTAssertEqual(here("a.json")?["access_token"] as? String, "mac")
        XCTAssertTrue(state.accounts.isEmpty, "so this Mac goes on renewing its own")
    }

    // MARK: - Logins that Claude Code renews

    func testTheRefreshTokenOfClaudeCodeStaysOnThisMac() async throws {
        let parked = [TokenRefreshService.parkedRefreshTokenKey: "claude-code-refresh"]
        try put("a.json", account("a@example.com", "a2", endsIn: 2, refresh: nil, type: "claude", parked))
        server.files["a.json"] = account("a@example.com", "a1", refresh: nil, type: "claude", parked)
        try put("b.json", account("b@example.com", "b1", refresh: "claude-code-too", type: "claude"))
        try await sync(isHeld: { $0["email"] as? String == "b@example.com" })
        XCTAssertEqual(server.files["a.json"]?["access_token"] as? String, "a2", "the server can use the access token")
        XCTAssertNil(server.files["a.json"]?[TokenRefreshService.parkedRefreshTokenKey])
        XCTAssertEqual(here("a.json")?[TokenRefreshService.parkedRefreshTokenKey] as? String, "claude-code-refresh")
        XCTAssertEqual(server.files["b.json"]?["access_token"] as? String, "b1")
        XCTAssertNil(server.files["b.json"]?["refresh_token"])
        XCTAssertEqual(here("b.json")?["refresh_token"] as? String, "claude-code-too")
    }

    func testAServerWithItsOwnSignInKeepsIt() {
        let mac = account("a@example.com", "mac", endsIn: 9, refresh: nil, type: "claude", [TokenRefreshService.parkedRefreshTokenKey: "x"])
        XCTAssertNil(AccountSync.newerSignIn(local: mac, remote: account("a@example.com", "server", refresh: "own", type: "claude")))
    }

    func testARefusedSignInDoesNotReplaceAWorkingOne() {
        let mac = account("a@example.com", "mac", endsIn: 9), other = account("a@example.com", "server")
        XCTAssertEqual(AccountSync.newerSignIn(local: mac, remote: other), .local)
        XCTAssertEqual(AccountSync.newerSignIn(local: mac, remote: other, localIsRefused: true), .remote)
    }

    // MARK: - Turning off and removing

    func testTurningAnAccountOffWorksFromBothSides() async throws {
        for name in ["a", "b"] {
            try put("\(name).json", account("\(name)@example.com", name))
            server.files["\(name).json"] = account("\(name)@example.com", name)
        }
        try await sync()
        try put("a.json", account("a@example.com", "a", ["disabled": true]))
        server.files["b.json"]?["disabled"] = true
        try await sync()
        XCTAssertEqual(server.files["a.json"]?["disabled"] as? Bool, true)
        XCTAssertEqual(here("b.json")?["disabled"] as? Bool, true)
        server.files["a.json"]?["disabled"] = false
        try await sync()
        XCTAssertEqual(here("a.json")?["disabled"] as? Bool, false)
    }

    func testAnAccountRemovedOnTheServerIsRemovedHere() async throws {
        for name in ["a", "b"] { try put("\(name).json", account("\(name)@example.com", name)) }
        try await sync()
        server.files["a.json"] = nil
        try await sync()
        XCTAssertNil(here("a.json"))
        XCTAssertNotNil(here("b.json"))
        XCTAssertNil(server.files["a.json"], "and is not sent back")
    }

    func testAServerThatLostEverythingRemovesNothing() async throws {
        for name in ["a", "b"] { try put("\(name).json", account("\(name)@example.com", name)) }
        try await sync()
        server.files = [:]
        try await sync()
        XCTAssertNotNil(here("a.json"))
        XCTAssertNotNil(here("b.json"))
    }

    func testAnAccountRemovedHereIsRemovedOnTheServerLater() async throws {
        try connection().save()
        for name in ["a", "b"] { try put("\(name).json", account("\(name)@example.com", name)) }
        try await sync()
        for name in ["a", "b"] {
            try FileManager.default.removeItem(at: folder.appendingPathComponent("\(name).json"))
            AccountSync.Removals.add("\(name).json")
        }
        // Signed in again before the server was reached.
        try put("b.json", account("b@example.com", "again", endsIn: 5))
        try await sync()
        XCTAssertNil(server.files["a.json"])
        XCTAssertNil(here("a.json"))
        XCTAssertEqual(server.files["b.json"]?["access_token"] as? String, "again")
        XCTAssertEqual(AccountSync.Removals.all(), [])
    }

    func testRemovingAnAccountTheServerNeverSharedLeavesItsOwnAlone() async throws {
        try connection().save()
        server.files["a.json"] = account("someone@example.com", "server")
        AccountSync.Removals.add("a.json")
        try await sync()
        XCTAssertEqual(server.files["a.json"]?["access_token"] as? String, "server")
        XCTAssertEqual(AccountSync.Removals.all(), [])
    }

    func testTheServerCannotChooseAFileOutsideTheFolder() async throws {
        for name in ["../out.json", ".hidden.json", "x.txt", "a/b.json"] { server.files[name] = account("a@example.com", "x") }
        try await sync()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("out.json").path))
    }

    func testProviderKeysFollowThisMac() async throws {
        let one = AccountSync.ProviderKey(provider: "Example", key: "made-up-1", definition: [:])
        let two = AccountSync.ProviderKey(provider: "Example", key: "made-up-2", definition: [:])
        server.keys = ["other|digest"]
        try await sync(keys: [one, two])
        XCTAssertEqual(server.keys, ["other|digest", one.id, two.id])
        server.keys.remove(two.id)
        try await sync(keys: [one, two])
        XCTAssertFalse(server.keys.contains(two.id), "removed in the console, so it stays removed")
        try await sync(keys: nil)
        XCTAssertTrue(server.keys.contains(one.id), "keys that cannot be read are not removed keys")
        try await sync(keys: [two])
        XCTAssertEqual(server.keys, ["other|digest"])
    }

    // MARK: - Address and renewals

    private func connection() throws -> ServerConnection {
        ServerConnection(address: try ServerConnection.address(from: "pi.example.ts.net"), consoleKey: "k", accessKey: "vr-a", name: "pi")
    }

    func testAddresses() throws {
        for (typed, wanted) in [
            ("https://pi.example.ts.net/management.html#/accounts", "https://pi.example.ts.net"), ("  Pi.example.ts.net ", "https://pi.example.ts.net"),
            ("https://pi.example.com:8443/", "https://pi.example.com:8443"),
            ("http://localhost:8317", "http://localhost:8317"),
        ] { XCTAssertEqual(try ServerConnection.address(from: typed).absoluteString, wanted, typed) }
        for wrong in ["", "not an address", "ftp://pi", "https://user:secret@pi.example.com"] {
            XCTAssertThrowsError(try ServerConnection.address(from: wrong), wrong) { XCTAssertEqual($0 as? ServerConnection.AddressError, .invalid) }
        }
        for open in ["http://pi.example.com", "http://192.168.1.5:8317", "http://100.100.1.2:8317", "http://pi.example.ts.net"] {
            XCTAssertThrowsError(try ServerConnection.address(from: open), open) { XCTAssertEqual($0 as? ServerConnection.AddressError, .notPrivate) }
        }
        XCTAssertEqual(try connection().port, 443)
        XCTAssertEqual(try connection().consolePage.absoluteString, "https://pi.example.ts.net/management.html")
    }

    func testOnlyOneComputerRenewsASignIn() {
        let now = Date()
        func server(_ link: RemoteServer.Link, _ kind: String, usable: Bool) -> Bool { RemoteServer.serverRenews(link, kind: kind, isUsable: usable, now: now) }
        for kind in ["claude", "antigravity"] {
            XCTAssertFalse(server(.notConnected, kind, usable: false))
            XCTAssertTrue(server(.online, kind, usable: false))
            XCTAssertTrue(server(.checking, kind, usable: false))
        }
        XCTAssertTrue(server(.away, "claude", usable: false), "the server may be running and renewing")
        XCTAssertFalse(server(.away, "antigravity", usable: false), "both can renew these")
        let justNow = RemoteServer.Link.down(since: now.addingTimeInterval(-10)), longAgo = RemoteServer.Link.down(since: now.addingTimeInterval(-600))
        XCTAssertTrue(server(justNow, "codex", usable: false), "it may only be restarting")
        XCTAssertTrue(server(longAgo, "codex", usable: true), "not needed yet")
        XCTAssertFalse(server(longAgo, "codex", usable: false))
    }

    func testWhyAServerCannotBeReached() {
        for (code, away) in [(URLError.Code.cannotFindHost, true), (.notConnectedToInternet, true), (.timedOut, false), (.cannotConnectToHost, false)] {
            if case .away = ServerAPI.failure(URLError(code)) { XCTAssertTrue(away, "\(code)") } else { XCTAssertFalse(away, "\(code)") }
        }
    }

    // MARK: - Limits

    func testLimitsOfTheServer() throws {
        let report = try ServerUsage.Report.decode(Data("""
        {"checking":false,"interval_minutes":5,"accounts":[
         {"auth_index":"1","name":"a.json","provider":"codex","state":"ok","message":"","checked_at":"2026-12-28T10:00:00Z","next_check_at":null,
          "plan":{"type":"pro","label":"ChatGPT Pro 200"},"headline":null,"groups":[],
          "windows":[{"id":"5h","label":"5-hour","unit":"percent","used_percent":42.5,"used":null,"total":null,"period_minutes":300,"resets_at":"2026-12-28T12:00:00Z","runs_out_at":null,"optional":false,"note":""}],
          "saved_resets":{"available":2,"usable_now":true,"next_expires_at":null,"use_url":""},"start":null},
         {"auth_index":"2","name":"k.json","provider":"kiro","state":"stale","message":"Kiro did not answer.","checked_at":"2026-12-28T10:00:00Z","plan":null,
          "windows":[{"id":"c","label":"Credits","unit":"credits","used_percent":25,"used":250,"total":1000,"period_minutes":null,"resets_at":null,"runs_out_at":null,"optional":false,"note":""}],
          "groups":null,"saved_resets":null},
         {"auth_index":"3","name":"off.json","provider":"claude","state":"needs_sign_in","message":"This sign-in has ended.","checked_at":null,"plan":null,"windows":[],"groups":[],"saved_resets":null}]}
        """.utf8))
        func account(_ id: String, _ type: ServiceType, expired: Date?) -> AuthAccount {
            AuthAccount(id: id, email: "a@example.com", login: nil, type: type, expired: expired, filePath: URL(fileURLWithPath: "/tmp/\(id)"), isDisabled: false)
        }
        let codex = try XCTUnwrap(ServerUsage.snapshot(report.accounts[0], for: account("a.json", .codex, expired: nil), type: .codex))
        XCTAssertEqual(codex.windows, [RateWindow(usedPercent: 42.5, windowMinutes: 300, resetsAt: ISO8601DateFormatter().date(from: "2026-12-28T12:00:00Z"), label: "5-hour")])
        XCTAssertEqual(codex.planLabel, "ChatGPT Pro 200")
        XCTAssertEqual(codex.rateLimitResets?.availableCount, 2)
        XCTAssertNil(codex.errorMessage)
        let kiro = try XCTUnwrap(ServerUsage.snapshot(report.accounts[1], for: account("k.json", .kiro, expired: nil), type: .kiro))
        XCTAssertTrue(kiro.isStale)
        XCTAssertEqual(kiro.errorMessage, "Kiro did not answer.")
        XCTAssertEqual(kiro.windows.first?.remainingValue, 750)
        XCTAssertEqual(kiro.windows.first?.displayStyle, .creditsRemaining)
        let ended = report.accounts[2]
        XCTAssertNil(ServerUsage.snapshot(ended, for: account("off.json", .claude, expired: .distantFuture), type: .claude), "this Mac's sign-in still works")
        XCTAssertEqual(ServerUsage.snapshot(ended, for: account("off.json", .claude, expired: .distantPast), type: .claude)?.errorMessage, "This sign-in has ended.")
    }
}
