import XCTest
@testable import CLIProxyMenuBar

/// A temporary folder with its own renewal ledger and health file, so nothing real is read or written.
struct TemporaryAccounts {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("viberouter-accounts-\(UUID().uuidString)")
    var auth: URL { root.appendingPathComponent("auth") }

    init() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("auth"), withIntermediateDirectories: true)
        AccountRenewal.directory = root.appendingPathComponent("renewal")
        AccountHealth.storeURL = root.appendingPathComponent("health.json")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func write(_ json: [String: Any], _ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        return url
    }

    func read(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    static func date(_ offset: TimeInterval) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset)) }

    static func token(_ claims: [String: Any], expiresIn: TimeInterval) -> String {
        var claims = claims
        claims["exp"] = Int(Date().addingTimeInterval(expiresIn).timeIntervalSince1970)
        let body = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "e30." + body + ".sig"
    }
}

/// Counts requests across tasks.
final class GrantLog: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String] = []
    func add(_ token: String) { lock.lock(); tokens.append(token); lock.unlock() }
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return tokens }
}

final class AccountRenewalTests: XCTestCase {
    private func account(_ kind: String, refresh: String, expires: TimeInterval = -60) -> [String: Any] {
        ["type": kind, "email": "a@example.com", "access_token": "at-old", "refresh_token": refresh,
         "expired": TemporaryAccounts.date(expires)]
    }

    func testEveryRotatingProviderKeepsItsReplacement() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        for kind in ["claude", "codex", "xai", "kiro", "kimi", "cursor", "antigravity", "gemini"] {
            let old = "rt-" + UUID().uuidString
            var saved = account(kind, refresh: old)
            saved["disabled"] = true
            let file = try store.write(saved, "auth/\(kind).json")
            let outcome = await TokenRefreshService.renew(file) { _, _ in
                .success(["access_token": "at-new", "refresh_token": "rt-new-" + kind, "expires_in": 3600])
            }
            XCTAssertEqual(outcome, .renewed, kind)
            let now = try store.read(file)
            XCTAssertEqual(now["access_token"] as? String, "at-new", kind)
            XCTAssertEqual(now["refresh_token"] as? String, "rt-new-" + kind, kind)
            XCTAssertEqual(now["disabled"] as? Bool, true, "paused accounts are renewed and stay paused")
            XCTAssertTrue(AccountRenewal.isConsumed(kind: kind, token: old), kind)
            XCTAssertNil(AccountRenewal.unsaved(kind: kind, token: old))
        }
    }

    func testAUsedTokenIsNeverSentAgain() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let log = GrantLog(), refresh = "rt-" + UUID().uuidString
        let file = try store.write(account("codex", refresh: refresh), "auth/codex-a.json")
        let send: TokenRefreshService.GrantSender = { _, payload in
            log.add(payload["refresh_token"] as? String ?? "")
            return .success(["access_token": "at-new", "refresh_token": "rt-next", "expires_in": 3600])
        }
        _ = await TokenRefreshService.renew(file, send: send)
        // A tool or an old backup puts the exchanged token back.
        try store.write(account("codex", refresh: refresh), "auth/codex-a.json")
        let second = await TokenRefreshService.renew(file, send: send)
        XCTAssertEqual(second, .refused)
        XCTAssertEqual(log.sent, [refresh])
        XCTAssertNotNil(AccountHealth.needsSignInReason("codex-a.json"))
    }

    func testARenewedLoginThatCouldNotBeSavedIsWrittenLater() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let log = GrantLog(), refresh = "rt-" + UUID().uuidString
        let file = try store.write(account("claude", refresh: refresh), "auth/claude-a.json")
        let send: TokenRefreshService.GrantSender = { _, _ in
            log.add(refresh)
            // The disk refuses writes from now on.
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.deletingLastPathComponent().path)
            return .success(["access_token": "at-new", "refresh_token": "rt-next", "expires_in": 3600])
        }
        let first = await TokenRefreshService.renew(file, send: send)
        XCTAssertEqual(first, .failed)
        XCTAssertNotNil(AccountRenewal.unsaved(kind: "claude", token: refresh))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.auth.path)
        let second = await TokenRefreshService.renew(file, send: send)
        XCTAssertEqual(second, .renewed)
        XCTAssertEqual(try store.read(file)["refresh_token"] as? String, "rt-next")
        XCTAssertEqual(log.sent.count, 1, "the provider was asked once")
        XCTAssertNil(AccountRenewal.unsaved(kind: "claude", token: refresh))
    }

    func testTwoRenewalsAtOnceSendOneRequest() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let log = GrantLog(), refresh = "rt-" + UUID().uuidString
        let file = try store.write(account("xai", refresh: refresh), "auth/xai-a.json")
        let send: TokenRefreshService.GrantSender = { _, _ in
            log.add(refresh)
            try? await Task.sleep(nanoseconds: 150_000_000)
            return .success(["access_token": "at-new", "refresh_token": "rt-next", "expires_in": 3600])
        }
        async let one = TokenRefreshService.renew(file, force: true, send: send)
        async let two = TokenRefreshService.renew(file, force: true, send: send)
        _ = await (one, two)
        XCTAssertEqual(log.sent.count, 1)
        XCTAssertEqual(try store.read(file)["refresh_token"] as? String, "rt-next")
    }

    func testOnlyAFinalAnswerAsksForANewSignIn() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let refresh = "rt-" + UUID().uuidString
        let file = try store.write(account("codex", refresh: refresh), "auth/codex-health.json")
        _ = await TokenRefreshService.renew(file) { _, _ in .failed }
        XCTAssertNil(AccountHealth.needsSignInReason("codex-health.json"))
        XCTAssertFalse(AccountRenewal.isConsumed(kind: "codex", token: refresh))
        _ = await TokenRefreshService.renew(file) { _, _ in .refused(.workspaceClosed) }
        XCTAssertEqual(AccountHealth.needsSignInReason("codex-health.json"), "This workspace is no longer active. Sign in with another workspace.")
        try AccountCredentialStore.save(account("codex", refresh: "rt-signed-in-again", expires: 3600), in: store.auth)
        XCTAssertNil(AccountHealth.needsSignInReason("codex-health.json"), "a new sign-in clears it")
    }

    func testRefusalsAreReadFromEveryProvidersAnswer() {
        func refusal(_ kind: String, _ status: Int, _ body: [String: Any]?) -> TokenRefreshService.Refusal? {
            TokenRefreshService.refusal(kind: kind, status: status, body: body)
        }
        XCTAssertEqual(refusal("claude", 400, ["error": "invalid_grant"]), .signedOut)
        XCTAssertEqual(refusal("codex", 401, ["error": ["code": "refresh_token_reused"]]), .signedOut)
        XCTAssertEqual(refusal("codex", 401, ["error": ["code": "deactivated_workspace"]]), .workspaceClosed)
        XCTAssertEqual(refusal("codex", 403, ["detail": ["code": "account_deactivated"]]), .accountClosed)
        XCTAssertEqual(refusal("kiro", 401, nil), .signedOut)
        XCTAssertEqual(refusal("cursor", 200, ["shouldLogout": true]), .signedOut)
        XCTAssertNil(refusal("claude", 429, ["error": "rate_limit_error"]))
        XCTAssertNil(refusal("claude", 500, ["error": "invalid_grant"]), "a broken server proves nothing")
        XCTAssertNil(refusal("gemini", 401, ["error": "invalid_client"]), "that is VibeRouter's mistake, not the account's")
        for reason in TokenRefreshService.Refusal.allCases { XCTAssertFalse(reason.reason.contains("_"), reason.reason) }
    }

    func testGeminiKeepsItsNestedTokenAndItsOwnClient() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let nested: [String: Any] = ["access_token": "at-old", "refresh_token": "1//rt", "client_id": "own-client", "client_secret": "own-secret",
                                     "expiry": TemporaryAccounts.date(-60), "scopes": ["https://www.googleapis.com/auth/cloud-platform"]]
        let file = try store.write(["type": "gemini", "email": "a@example.com", "project_id": "p", "token": nested], "auth/gemini-a.json")
        XCTAssertEqual(TokenRefreshService.googleClient(for: ["token": nested], kind: "gemini").id, "own-client")
        XCTAssertEqual(TokenRefreshService.googleClient(for: [:], kind: "gemini"), TokenRefreshService.geminiCLIClient)
        let outcome = await TokenRefreshService.renew(file) { _, _ in .success(["access_token": "at-new", "expires_in": 3600]) }
        XCTAssertEqual(outcome, .renewed)
        let saved = try store.read(file)
        let token = try XCTUnwrap(saved["token"] as? [String: Any])
        XCTAssertEqual(token["access_token"] as? String, "at-new")
        XCTAssertEqual(token["refresh_token"] as? String, "1//rt", "Google keeps the refresh token")
        XCTAssertNil(saved["access_token"], "a second copy would go stale")
        let creds = try XCTUnwrap(NativeSessionManager.geminiCredentials(from: TokenRefreshService.flattenedAuth(saved)))
        XCTAssertEqual(creds["access_token"] as? String, "at-new")
        XCTAssertEqual(creds["scope"] as? String, "https://www.googleapis.com/auth/cloud-platform", "the scopes the login really has")
        XCTAssertGreaterThan((creds["expiry_date"] as? Int64) ?? 0, Int64(Date().timeIntervalSince1970 * 1000))
    }

    func testAnAnswerForAnotherAccountDoesNotReplaceThisOne() async throws {
        let store = try TemporaryAccounts(); defer { store.remove() }
        let file = try store.write(account("claude", refresh: "rt-" + UUID().uuidString), "auth/claude-mixed.json")
        let outcome = await TokenRefreshService.renew(file) { _, _ in
            .success(["access_token": "at-b", "refresh_token": "rt-b", "expires_in": 3600,
                      "account": ["uuid": "user-b", "email_address": "b@example.com"], "organization": ["uuid": "org-b"]])
        }
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(try store.read(file)["access_token"] as? String, "at-old")
        let others = try FileManager.default.contentsOfDirectory(at: store.auth, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && $0.lastPathComponent != file.lastPathComponent }
        XCTAssertEqual(others.count, 1)
        XCTAssertEqual(try store.read(XCTUnwrap(others.first))["email"] as? String, "b@example.com")
        XCTAssertNotNil(AccountHealth.needsSignInReason(file.lastPathComponent))
    }
}
