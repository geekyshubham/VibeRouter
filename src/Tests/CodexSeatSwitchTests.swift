import XCTest
@testable import CLIProxyMenuBar

/// Edge-case coverage for multi-seat Codex (Go ↔ Team), matching Cockpit's account_id model.
final class CodexSeatSwitchTests: XCTestCase {
    private let goAccountID = "b8490ad0-efd0-4413-a1f3-38e7e1dcb977"
    private let teamAccountID = "f7268a18-b7e1-42d3-b4b1-286f67b74b4d"

    // MARK: - JWT helpers under test

    func testAccessTokenExpiryPastAndFuture() {
        let past = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
            exp: Date().addingTimeInterval(-3600)
        )
        let future = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
            exp: Date().addingTimeInterval(3600)
        )
        XCTAssertTrue(CodexWorkspaceCredentials.Payload(
            accessToken: past,
            refreshToken: "rt",
            idToken: nil,
            accountID: goAccountID,
            email: "a@b.c",
            planType: "go",
            source: "test"
        ).isAccessExpired)
        XCTAssertFalse(CodexWorkspaceCredentials.Payload(
            accessToken: future,
            refreshToken: "rt",
            idToken: nil,
            accountID: teamAccountID,
            email: "a@b.c",
            planType: "team",
            source: "test"
        ).isAccessExpired)
    }

    func testPickBestPrefersNonExpiredJWTMatch() {
        let expiredGo = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
                exp: Date().addingTimeInterval(-7200)
            ),
            refreshToken: "rt-dead",
            idToken: nil,
            accountID: goAccountID,
            email: "user@example.com",
            planType: "go",
            source: "cockpit:go.json"
        )
        let liveTeam = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
                exp: Date().addingTimeInterval(7200)
            ),
            refreshToken: "rt-live",
            idToken: nil,
            accountID: teamAccountID,
            email: "user@example.com",
            planType: "team",
            source: "seed"
        )
        // Same seat: live wins over expired.
        let liveGo = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
                exp: Date().addingTimeInterval(7200)
            ),
            refreshToken: "rt-live-go",
            idToken: nil,
            accountID: goAccountID,
            email: "user@example.com",
            planType: "go",
            source: "cli-proxy:codex-seat.json"
        )
        let bestGo = CodexWorkspaceCredentials.pickBest(among: [expiredGo, liveGo])
        XCTAssertEqual(bestGo?.accessToken, liveGo.accessToken)

        // Different seats are independent — pickBest among mixed still returns highest score.
        let best = CodexWorkspaceCredentials.pickBest(among: [expiredGo, liveTeam])
        XCTAssertEqual(best?.accountID, teamAccountID)
    }

    func testResolveFailsClosedForForeignSeatWithoutLineage() {
        let goJWT = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
            exp: Date().addingTimeInterval(3600)
        )
        let seed: [String: Any] = [
            "access_token": goJWT,
            "account_id": goAccountID,
            "email": "spec-only-unique@example.com",
            "type": "codex",
        ]
        let resolved = CodexWorkspaceCredentials.resolve(
            preferredAccountID: teamAccountID,
            seed: seed,
            email: "spec-only-unique@example.com"
        )
        // No team lineage for this unique email → nil (must not return Go JWT).
        if let resolved {
            XCTAssertEqual(resolved.accountID.lowercased(), teamAccountID.lowercased())
            XCTAssertNotEqual(
                CodexWorkspaceCredentials.chatgptAccountID(from: resolved.accessToken)?.lowercased(),
                goAccountID.lowercased()
            )
        } else {
            XCTAssertNil(resolved)
        }
    }

    func testResolveOwnSeatFromSeed() {
        let goJWT = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
            exp: Date().addingTimeInterval(3600)
        )
        let seed: [String: Any] = [
            "access_token": goJWT,
            "account_id": goAccountID,
            "email": "user@example.com",
            "type": "codex",
        ]
        let resolved = CodexWorkspaceCredentials.resolve(
            preferredAccountID: goAccountID,
            seed: seed,
            email: "user@example.com"
        )
        XCTAssertEqual(resolved?.accountID.lowercased(), goAccountID.lowercased())
        XCTAssertEqual(CodexWorkspaceCredentials.chatgptPlanType(from: resolved?.accessToken), "go")
    }

    func testScorePrefersRecentlyExpiredCliProxyOverAncientCockpit() {
        let recent = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
                exp: Date().addingTimeInterval(-3600)
            ),
            refreshToken: "rt-recent",
            idToken: nil,
            accountID: teamAccountID,
            email: "user@example.com",
            planType: "team",
            source: "cli-proxy:codex-seat.json"
        )
        let ancient = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
                exp: Date().addingTimeInterval(-47 * 24 * 3600)
            ),
            refreshToken: "rt-ancient",
            idToken: nil,
            accountID: teamAccountID,
            email: "user@example.com",
            planType: "team",
            source: "cockpit:codex_old.json"
        )
        XCTAssertGreaterThan(
            CodexWorkspaceCredentials.score(recent),
            CodexWorkspaceCredentials.score(ancient),
            "stale Cockpit copy must not outrank a newer cli-proxy token"
        )
        XCTAssertEqual(
            CodexWorkspaceCredentials.pickBest(among: [ancient, recent])?.refreshToken,
            "rt-recent"
        )
    }

    func testUniqueRefreshLineagesNewestFirstDropsDuplicateRT() {
        let ancient = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
                exp: Date().addingTimeInterval(-40 * 24 * 3600)
            ),
            refreshToken: "rt-old",
            idToken: nil,
            accountID: teamAccountID,
            email: "user@example.com",
            planType: "team",
            source: "cockpit:old.json"
        )
        let mid = CodexWorkspaceCredentials.Payload(
            accessToken: Self.makeUnsignedJWT(
                auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
                exp: Date().addingTimeInterval(-2 * 24 * 3600)
            ),
            refreshToken: "rt-mid",
            idToken: nil,
            accountID: teamAccountID,
            email: "user@example.com",
            planType: "team",
            source: "cli-proxy:codex-seat.json"
        )
        let midDup = CodexWorkspaceCredentials.Payload(
            accessToken: mid.accessToken,
            refreshToken: "rt-mid",
            idToken: nil,
            accountID: teamAccountID,
            email: "user@example.com",
            planType: "team",
            source: "seed"
        )
        let order = CodexWorkspaceCredentials.uniqueRefreshLineages([ancient, midDup, mid])
        XCTAssertEqual(order.compactMap(\.refreshToken), ["rt-mid", "rt-old"])
    }

    func testSeatFilenameIsStablePerAccountID() {
        let a = CodexWorkspaceCredentials.seatFilename(accountID: teamAccountID)
        let b = CodexWorkspaceCredentials.seatFilename(accountID: teamAccountID.uppercased())
        XCTAssertEqual(a, b)
        XCTAssertEqual(a, "codex-seat-\(teamAccountID).json")
        XCTAssertNotEqual(
            CodexWorkspaceCredentials.seatFilename(accountID: goAccountID),
            a
        )
    }

    func testKeychainAccountNameStable() {
        let home = URL(fileURLWithPath: "/Users/example/.codex")
        let name = CodexWorkspaceCredentials.keychainAccountName(codexHome: home)
        XCTAssertTrue(name.hasPrefix("cli|"))
        XCTAssertEqual(name.count, 20)
        XCTAssertEqual(name, CodexWorkspaceCredentials.keychainAccountName(codexHome: home))
    }

    func testPreferredPlanDoesNotDemoteTeamToGo() {
        let preferred = ChatGPTPlanFormatter.preferredPlanType(
            usagePlan: "go",
            membershipPlan: "team",
            jwtPlan: "go",
            structure: "workspace",
            workspaceName: "CR"
        )
        XCTAssertEqual(preferred, "team")
    }

    // MARK: - Active session match (two Team users must not both show Active)

    func testSameTeamDifferentEmailsOnlyNativeLoginIsCurrent() {
        let teamID = teamAccountID
        let identity = NativeSessionIdentity(
            email: "teammate-a@example.com",
            accountID: teamID,
            plan: "team"
        )
        // Native login: same seat + same email → current
        XCTAssertTrue(
            NativeSessionManager.matchesSession(
                accountType: .codex,
                accountEmail: "teammate-a@example.com",
                accountSeatID: teamID,
                identity: identity
            )
        )
        // Other user on same Team org (shared chatgpt_account_id) → NOT current
        XCTAssertFalse(
            NativeSessionManager.matchesSession(
                accountType: .codex,
                accountEmail: "teammate-b@example.com",
                accountSeatID: teamID,
                identity: identity
            )
        )
    }

    func testSameEmailDifferentSeatsOnlyMatchingSeatIsCurrent() {
        let identity = NativeSessionIdentity(
            email: "user@example.com",
            accountID: teamAccountID,
            plan: "team"
        )
        XCTAssertTrue(
            NativeSessionManager.matchesSession(
                accountType: .codex,
                accountEmail: "user@example.com",
                accountSeatID: teamAccountID,
                identity: identity
            )
        )
        XCTAssertFalse(
            NativeSessionManager.matchesSession(
                accountType: .codex,
                accountEmail: "user@example.com",
                accountSeatID: goAccountID,
                identity: identity
            ),
            "Go seat must not show Active when native Codex is on Team"
        )
    }

    // MARK: - Auth identity (UI must not collapse Go + Team by email)

    func testCodexIdentityKeyIncludesAccountID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("viberouter-seat-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let goURL = dir.appendingPathComponent("codex-go.json")
        let teamURL = dir.appendingPathComponent("codex-team.json")
        let goJWT = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
            exp: Date().addingTimeInterval(3600)
        )
        let teamJWT = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
            exp: Date().addingTimeInterval(3600)
        )
        try writeAuth(at: goURL, email: "user@example.com", access: goJWT, accountID: goAccountID, plan: "go")
        try writeAuth(at: teamURL, email: "user@example.com", access: teamJWT, accountID: teamAccountID, plan: "team")

        let goAccount = AuthAccount(
            id: goURL.lastPathComponent,
            email: "user@example.com",
            login: nil,
            type: .codex,
            expired: nil,
            filePath: goURL,
            isDisabled: false,
            planLabel: "ChatGPT Go"
        )
        let teamAccount = AuthAccount(
            id: teamURL.lastPathComponent,
            email: "user@example.com",
            login: nil,
            type: .codex,
            expired: nil,
            filePath: teamURL,
            isDisabled: false,
            planLabel: "ChatGPT Team"
        )

        let goKey = AuthManager.identityKey(for: goAccount)
        let teamKey = AuthManager.identityKey(for: teamAccount)
        XCTAssertNotEqual(goKey, teamKey, "Go and Team seats must not share UI identity")
        // The key is a digest, so it can be logged and compared without naming the account.
        XCTAssertFalse(goKey.contains("user@example.com") || goKey.contains(goAccountID))
    }

    /// Without an answer from OpenAI the newest token may still be the live one. Sending an older
    /// copy then would end the login.
    func testNoAnswerStopsInsteadOfTryingOlderTokens() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let dead = Self.makeUnsignedJWT(auth: ["chatgpt_account_id": goAccountID], exp: Date().addingTimeInterval(-7200))
        let log = GrantLog(), email = "no-answer-\(UUID().uuidString)@example.com"
        let result = await CodexWorkspaceCredentials.resolveFresh(
            preferredAccountID: goAccountID,
            seed: ["type": "codex", "access_token": dead, "refresh_token": "rt-newest", "account_id": goAccountID, "email": email],
            email: email, refresh: { log.add($0); return .failed })
        guard case .failure(let error) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(error, .unreachable)
        XCTAssertEqual(log.sent, ["rt-newest"])
    }

    func testResolveFreshFailsWhenAccessExpiredAndRefreshDead() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let expiredJWT = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": goAccountID, "chatgpt_plan_type": "go"],
            exp: Date().addingTimeInterval(-7200)
        )
        let seed: [String: Any] = [
            "access_token": expiredJWT,
            "refresh_token": "rt.1.definitely-invalid-for-test-\(UUID().uuidString)",
            "account_id": goAccountID,
            "email": "fresh-fail-\(UUID().uuidString)@example.com",
            "type": "codex",
        ]
        let result = await CodexWorkspaceCredentials.resolveFresh(
            preferredAccountID: goAccountID,
            seed: seed,
            email: seed["email"] as? String,
            refresh: { _ in .refused(.signedOut) }
        )
        switch result {
        case .success:
            XCTFail("expected refresh failure for dead RT")
        case .failure(let err):
            if case .refreshFailed(let id, _) = err {
                XCTAssertEqual(id.lowercased(), goAccountID.lowercased())
            } else {
                XCTFail("unexpected error \(err)")
            }
        }
    }

    func testResolveFreshSucceedsWhenAccessStillValidWithoutRefresh() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let liveJWT = Self.makeUnsignedJWT(
            auth: ["chatgpt_account_id": teamAccountID, "chatgpt_plan_type": "team"],
            exp: Date().addingTimeInterval(7200)
        )
        let seed: [String: Any] = [
            "access_token": liveJWT,
            "refresh_token": "rt.unused",
            "account_id": teamAccountID,
            "email": "live-ok-\(UUID().uuidString)@example.com",
            "type": "codex",
        ]
        let result = await CodexWorkspaceCredentials.resolveFresh(
            preferredAccountID: teamAccountID,
            seed: seed,
            email: seed["email"] as? String
        )
        switch result {
        case .success(let payload):
            XCTAssertEqual(payload.accountID.lowercased(), teamAccountID.lowercased())
            XCTAssertEqual(CodexWorkspaceCredentials.chatgptPlanType(from: payload.accessToken), "team")
        case .failure(let err):
            XCTFail("unexpected failure \(err)")
        }
    }

    // MARK: - Helpers

    private func writeAuth(
        at url: URL,
        email: String,
        access: String,
        accountID: String,
        plan: String
    ) throws {
        let record: [String: Any] = [
            "type": "codex",
            "email": email,
            "access_token": access,
            "account_id": accountID,
            "plan_type": plan,
        ]
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted])
        try data.write(to: url)
    }

    /// Minimal unsigned JWT (header.payload.sig) — only payload is parsed by production code.
    private static func makeUnsignedJWT(auth: [String: Any], exp: Date) -> String {
        let header = Data(#"{"alg":"none","typ":"JWT"}"#.utf8).base64URL()
        let payloadObj: [String: Any] = [
            "https://api.openai.com/auth": auth,
            "exp": Int(exp.timeIntervalSince1970),
        ]
        let payloadData = try! JSONSerialization.data(withJSONObject: payloadObj)
        let payload = payloadData.base64URL()
        return "\(header).\(payload).sig"
    }
}

private extension Data {
    func base64URL() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
