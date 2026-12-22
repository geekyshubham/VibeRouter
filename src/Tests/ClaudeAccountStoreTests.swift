import XCTest
@testable import CLIProxyMenuBar

/// Claude Code's login is merged, never replaced, and one address with two organisations stays two accounts.
final class ClaudeAccountStoreTests: XCTestCase {
    private final class Item {
        var data: Data?
        var refuses = false
        init(_ json: [String: Any]?) { data = json.map { try! JSONSerialization.data(withJSONObject: $0) } }
        var json: [String: Any] { data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
    }

    private func claude(_ store: TemporaryAccounts, _ item: Item) -> ClaudeCodeStore {
        var claude = ClaudeCodeStore(
            configURLs: [store.root.appendingPathComponent(".claude.json"), store.root.appendingPathComponent(".claude/.claude.json")],
            credentialsURL: store.root.appendingPathComponent(".claude/.credentials.json"),
            configDirectory: store.root.appendingPathComponent(".claude"),
            readItem: { (item.data, item.data == nil ? errSecItemNotFound : errSecSuccess) },
            writeItem: { if item.refuses { throw NativeKeychain.WriteError.refused }; item.data = $0 },
            removeItem: { item.data = nil; return true })
        claude.lockTimeout = 0.3
        return claude
    }

    private let incoming: [String: Any] = [
        "type": "claude", "email": "b@example.com", "access_token": "b-at", "viberouter_parked_refresh_token": "b-rt",
        "expired": "2030-01-01T00:00:00Z",
        "viberouter_claude_oauth": ["scopes": ["user:inference", "org:create_api_key"], "rateLimitTier": "max", "future": 1]]
    private let account: [String: Any] = ["accountUuid": "user-b", "organizationUuid": "org-b", "emailAddress": "b@example.com"]

    func testSwitchKeepsEverythingElseClaudeCodeStores() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let item = Item(["claudeAiOauth": ["accessToken": "a-at", "refreshToken": "a-rt", "onlyForA": true],
                         "mcpOAuth": ["server": ["accessToken": "mcp"]], "organizationUuid": "org-a", "access_token": "legacy"])
        // Dotfile managers keep the real file elsewhere.
        let real = try store.write(["oauthAccount": ["emailAddress": "a@example.com", "displayName": "A"], "projects": ["/p": 1]], "dotfiles/claude.json")
        let link = store.root.appendingPathComponent(".claude.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let session = try XCTUnwrap(ClaudeCodeStore.session(from: incoming))
        try claude(store, item).install(session: session, account: account)

        XCTAssertNotNil(item.json["mcpOAuth"])
        XCTAssertEqual(item.json["organizationUuid"] as? String, "org-b")
        XCTAssertNil(item.json["access_token"])
        let oauth = try XCTUnwrap(item.json["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["refreshToken"] as? String, "b-rt")
        XCTAssertEqual(oauth["scopes"] as? [String], ["user:inference", "org:create_api_key"])
        XCTAssertEqual(oauth["future"] as? Int, 1)
        XCTAssertNil(oauth["onlyForA"], "nothing of the previous account's session stays")
        let config = try store.read(real)
        XCTAssertNotNil(config["projects"])
        XCTAssertNil((config["oauthAccount"] as? [String: Any])?["displayName"], "the whole account is replaced")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: LoginBackup.url(for: link).path), "no login copy stays behind")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.appendingPathComponent(".claude/.claude.json").path), "no stub is written")
    }

    func testDamagedSettingsStopTheSwitchBeforeAnythingChanges() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let item = Item(["claudeAiOauth": ["accessToken": "a-at", "refreshToken": "a-rt"]])
        let config = store.root.appendingPathComponent(".claude.json")
        try Data("{\"projects\": {".utf8).write(to: config)
        let before = item.data
        do {
            try claude(store, item).install(session: ["accessToken": "b"], account: account)
            XCTFail("a damaged file must stop the switch")
        } catch { XCTAssertTrue(error.localizedDescription.contains("damaged"), error.localizedDescription) }
        XCTAssertEqual(item.data, before)
        XCTAssertEqual(try Data(contentsOf: config), Data("{\"projects\": {".utf8))
    }

    func testARefusedKeychainLeavesTheFilesAlone() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let item = Item(["claudeAiOauth": ["accessToken": "a-at", "refreshToken": "a-rt"]])
        let config = try store.write(["oauthAccount": ["emailAddress": "a@example.com"]], ".claude.json")
        item.refuses = true
        XCTAssertNil(try? claude(store, item).install(session: ["accessToken": "b"], account: account))
        XCTAssertEqual((try store.read(config)["oauthAccount"] as? [String: Any])?["emailAddress"] as? String, "a@example.com")
    }

    func testClaudeCodesLockIsRespected() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let item = Item(["claudeAiOauth": ["accessToken": "a-at", "refreshToken": "a-rt"]])
        let config = try store.write(["oauthAccount": ["emailAddress": "a@example.com"]], ".claude.json")
        let lock = URL(fileURLWithPath: PrivateFile.target(of: config).path + ".lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        XCTAssertNil(try? claude(store, item).install(session: ["accessToken": "b"], account: account))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path), "someone else's lock stays")
        try FileManager.default.removeItem(at: lock)
        try claude(store, item).install(session: ["accessToken": "b"], account: account)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
    }

    func testRenewedTokensReachOnlyTheSessionTheyCameFrom() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let item = Item(["claudeAiOauth": ["accessToken": "a-at", "refreshToken": "a-rt", "scopes": ["x"]]])
        let renewed: [String: Any] = ["type": "claude", "access_token": "new-at", "refresh_token": "new-rt"]
        try claude(store, item).updateTokens(from: "someone-elses", to: renewed)
        XCTAssertEqual((item.json["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String, "a-at")
        try claude(store, item).updateTokens(from: "a-rt", to: renewed)
        let oauth = try XCTUnwrap(item.json["claudeAiOauth"] as? [String: Any])
        XCTAssertEqual(oauth["refreshToken"] as? String, "new-rt")
        XCTAssertEqual(oauth["scopes"] as? [String], ["x"])
    }

    // MARK: - Two organisations on one address

    private func login(_ organization: String?, access: String, refresh: String) -> [String: Any] {
        var login: [String: Any] = ["type": "claude", "email": "a@example.com", "access_token": access, "refresh_token": refresh,
                                    "expired": TemporaryAccounts.date(3600)]
        login["account_uuid"] = organization == nil ? nil : "user-a"
        login["organization_uuid"] = organization
        return login
    }

    private func profile(_ organization: String) -> [String: Any] {
        let json: [String: Any] = ["account": ["uuid": "user-a", "email": "a@example.com"], "organization": ["uuid": organization, "name": organization]]
        return ClaudeAccountIdentity.profile(from: try! JSONSerialization.data(withJSONObject: json))!
    }

    func testTwoOrganisationsOnOneAddressStayTwoAccounts() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let one = try AccountCredentialStore.save(login("org-1", access: "at-1", refresh: "rt-1"), in: store.auth)
        let two = try AccountCredentialStore.save(login("org-2", access: "at-2", refresh: "rt-2"), in: store.auth)
        XCTAssertNotEqual(one, two)
        let again = try AccountCredentialStore.save(login("org-1", access: "at-1b", refresh: "rt-1b"), in: store.auth)
        XCTAssertEqual(again, one, "signing in again updates the same organisation")
        XCTAssertEqual(try store.read(two)["access_token"] as? String, "at-2")
    }

    func testOlderFilesLearnTheirOrganisationWithoutLosingAny() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let old1 = "old-1-" + UUID().uuidString, old2 = "old-2-" + UUID().uuidString, copy = "copy-" + UUID().uuidString
        try store.write(login(nil, access: old1, refresh: "rt-1"), "auth/claude-a.json")
        try store.write(login(nil, access: old2, refresh: "rt-2"), "auth/claude-b.json")
        try store.write(login(nil, access: copy, refresh: "rt-1"), "auth/claude-copy.json")
        let organizations = [old1: "org-1", old2: "org-2", copy: "org-1"]
        await ClaudeAccountIdentity.identifyFiles(in: store.auth) { access in organizations[access].map(self.profile) }
        let files = try FileManager.default.contentsOfDirectory(at: store.auth, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        let found = try files.map { try store.read($0)["organization_uuid"] as? String ?? "" }.sorted()
        XCTAssertEqual(found, ["org-1", "org-2"], "one file per organisation, the copy merged")
    }

    func testAFileWithSomeoneElsesTokensIsNotRelabelled() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let access = "mixed-" + UUID().uuidString
        let file = try store.write(["type": "claude", "email": "b@example.com", "access_token": access, "refresh_token": "rt",
                                    "expired": TemporaryAccounts.date(3600)], "auth/claude-mixed.json")
        await ClaudeAccountIdentity.identifyFiles(in: store.auth) { _ in self.profile("org-1") }
        XCTAssertEqual(try store.read(file)["email"] as? String, "b@example.com")
        XCTAssertNil(try store.read(file)["organization_uuid"])
        XCTAssertNotNil(AccountHealth.needsSignInReason("claude-mixed.json"))
    }

    func testTheSettingsFileNeverNamesAnUnprovenSession() {
        let owner: [String: Any] = ["type": "claude", "email": "b@example.com", "account_uuid": "user-b", "organization_uuid": "org-b"]
        let anonymous: [String: Any] = ["type": "claude", "access_token": "at-anonymous", "refresh_token": "rt-anonymous"]
        let named = ClaudeAccountIdentity.named(anonymous, by: owner)
        XCTAssertNil(named["email"])
        let file: [String: Any] = ["type": "claude", "email": "b@example.com", "access_token": "b-at", "refresh_token": "b-rt"]
        XCTAssertFalse(ClaudeAccountIdentity.isSameLogin(file: file, native: named), "tokens are not copied on a claim")
        XCTAssertTrue(ClaudeAccountIdentity.mayHold(file: file, native: named), "but nobody else renews it either")
        var proven = anonymous
        proven["account_uuid"] = "user-b"
        proven["organization_uuid"] = "org-b"
        XCTAssertEqual(ClaudeAccountIdentity.named(proven, by: owner)["email"] as? String, "b@example.com")
        proven["account_uuid"] = "user-a"
        XCTAssertNil(ClaudeAccountIdentity.named(proven, by: owner)["email"])
    }

    func testANewSignInReplacesOnlyItsOwnOrganisation() throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        try Data("port: 1\n".utf8).write(to: store.root.appendingPathComponent("config.yaml"))
        func signIn(_ record: [String: Any], lookUp: (String) -> [String: Any]?) throws -> [URL] {
            let staging = try AuthLoginStaging(configPath: store.root.appendingPathComponent("config.yaml").path, targetDirectory: store.auth)
            defer { staging.cleanup() }
            try JSONSerialization.data(withJSONObject: record).write(to: staging.authDirectory.appendingPathComponent("claude.json"))
            return try staging.importAccounts(lookUp: lookUp)
        }
        let old = try store.write(login(nil, access: "old-at", refresh: "old-rt"), "auth/claude-old.json")
        XCTAssertNil(try? signIn(login(nil, access: "new-at", refresh: "new-rt")) { _ in nil }, "an unknown organisation never overwrites")
        XCTAssertEqual(try store.read(old)["access_token"] as? String, "old-at")
        let added = try signIn(login(nil, access: "new-at", refresh: "new-rt")) { _ in self.profile("org-2") }
        XCTAssertNotEqual(added.first?.lastPathComponent, "claude-old.json")
        AccountHealth.markNeedsSignIn("claude-old.json", reason: "ended")
        let replaced = try signIn(login(nil, access: "again-at", refresh: "again-rt")) { _ in self.profile("org-1") }
        XCTAssertEqual(replaced.first?.lastPathComponent, "claude-old.json", "a login that ended is replaced in place")
        XCTAssertNil(AccountHealth.needsSignInReason("claude-old.json"))
    }
}
