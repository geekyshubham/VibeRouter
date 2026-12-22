import CryptoKit
import SQLite3
import XCTest
@testable import CLIProxyMenuBar

final class ClaudeDesktopSessionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-desktop-\(UUID().uuidString)")
    private var session: ClaudeDesktopSession {
        ClaudeDesktopSession(appSupport: root.appendingPathComponent("Claude"), vault: root.appendingPathComponent("vault"))
    }
    private let accountA = "aaaaaaaa-0000-4000-8000-000000000001"
    private let accountB = "bbbbbbbb-0000-4000-8000-000000000002"

    deinit { try? FileManager.default.removeItem(at: root) }

    private func makeProfile() throws {
        try FileManager.default.createDirectory(at: session.appSupport, withIntermediateDirectories: true)
        try sql("""
            CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
            INSERT INTO meta VALUES('version','24');
            CREATE TABLE cookies(creation_utc INTEGER NOT NULL,host_key TEXT NOT NULL,top_frame_site_key TEXT NOT NULL,name TEXT NOT NULL,value TEXT NOT NULL,encrypted_value BLOB NOT NULL,path TEXT NOT NULL,expires_utc INTEGER NOT NULL,is_secure INTEGER NOT NULL,is_httponly INTEGER NOT NULL,last_access_utc INTEGER NOT NULL,has_expires INTEGER NOT NULL,is_persistent INTEGER NOT NULL,priority INTEGER NOT NULL,samesite INTEGER NOT NULL,source_scheme INTEGER NOT NULL,source_port INTEGER NOT NULL,last_update_utc INTEGER NOT NULL,source_type INTEGER NOT NULL,has_cross_site_ancestor INTEGER NOT NULL,UNIQUE (host_key, top_frame_site_key, has_cross_site_ancestor, name, path, source_scheme, source_port));
            """)
        try cookie(host: ".example.com", name: "other", secret: "keep-me")
    }

    func testSwitchingSavesTheOutgoingLoginAndSignsOutForAnAccountWithoutOne() throws {
        try makeProfile()
        try signIn(accountA, secret: "session-a")

        XCTAssertEqual(try session.switchTo(accountUuid: accountB), .needsSignIn)

        XCTAssertFalse(session.isSignedIn())
        XCTAssertEqual(try secrets(), ["other": "keep-me"])
        XCTAssertNil(session.loadConfig()["oauth:tokenCache"])
        XCTAssertEqual(session.loadConfig()["locale"] as? String, "en-US")
        XCTAssertEqual(session.savedSnapshot(for: accountA)?.config["oauth:tokenCache"], "djEw-token-session-a")
    }

    func testSwitchingBackRestoresEachAccountsOwnLogin() throws {
        try makeProfile()
        try signIn(accountA, secret: "session-a")
        _ = try session.switchTo(accountUuid: accountB)
        try signIn(accountB, secret: "session-b")

        XCTAssertEqual(try session.switchTo(accountUuid: accountA), .restored)
        XCTAssertEqual(try secrets(), ["other": "keep-me", "sessionKey": "session-a", "lastActiveOrg": "org-session-a"])
        XCTAssertEqual(session.currentAccountUuid(), accountA)
        XCTAssertEqual(session.loadConfig()["oauth:tokenCache"] as? String, "djEw-token-session-a")

        XCTAssertEqual(try session.switchTo(accountUuid: accountB), .restored)
        XCTAssertEqual(try secrets()["sessionKey"], "session-b")
        XCTAssertEqual(session.currentAccountUuid(), accountB)
    }

    func testSwitchingToTheSignedInAccountKeepsItsLogin() throws {
        try makeProfile()
        try signIn(accountA, secret: "session-a")
        XCTAssertEqual(try session.switchTo(accountUuid: accountA), .restored)
        XCTAssertEqual(try secrets()["sessionKey"], "session-a")
    }

    func testLoginFromAnOlderCookieFormatIsNotRestored() throws {
        try makeProfile()
        try signIn(accountA, secret: "session-a")
        _ = try session.switchTo(accountUuid: accountB)
        try sql("UPDATE meta SET value='25' WHERE key='version'")

        XCTAssertEqual(try session.switchTo(accountUuid: accountA), .needsSignIn)
        XCTAssertFalse(session.isSignedIn())
    }

    func testPendingJournalIsReadAndClearedOnWrite() throws {
        try makeProfile()
        try writeConfig(["locale": "en-US", "lastKnownAccountUuid": accountA])
        let current = try Data(contentsOf: session.configURL)
        let pending = try JSONSerialization.data(withJSONObject: ["locale": "fr-FR", "lastKnownAccountUuid": accountA, "oauth:tokenCache": "djEw-x"])
        let header = "\(sha(pending)) \(sha(current)) .\n"
        try (Data(header.utf8) + pending).write(to: session.journalURL)

        XCTAssertEqual(session.loadConfig()["locale"] as? String, "fr-FR")
        try session.signOut()
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.journalURL.path))
        XCTAssertEqual(session.loadConfig()["locale"] as? String, "fr-FR")
        XCTAssertNil(session.loadConfig()["oauth:tokenCache"])
    }

    func testStaleJournalIsIgnored() throws {
        try makeProfile()
        try writeConfig(["locale": "en-US"])
        let pending = try JSONSerialization.data(withJSONObject: ["locale": "fr-FR"])
        try (Data("\(sha(pending)) \(sha(Data("older".utf8))) .\n".utf8) + pending).write(to: session.journalURL)
        XCTAssertEqual(session.loadConfig()["locale"] as? String, "en-US")
    }

    func testSwitchNoteWhenTheAppIsOpenOrTheAccountIsUnknown() throws {
        try makeProfile()
        XCTAssertTrue(NativeSessionManager.switchClaudeDesktop(to: accountA, appRunning: true, label: "A", session: session)
            .contains("was open"))
        XCTAssertTrue(NativeSessionManager.switchClaudeDesktop(to: nil, appRunning: false, label: "A", session: session)
            .contains("could not be looked up"))
    }

    // MARK: - Helpers

    private func signIn(_ uuid: String, secret: String) throws {
        try sql("DELETE FROM cookies WHERE host_key LIKE '%claude.ai'")
        try cookie(host: ".claude.ai", name: "sessionKey", secret: secret)
        try cookie(host: "claude.ai", name: "lastActiveOrg", secret: "org-\(secret)")
        try writeConfig(["locale": "en-US", "lastKnownAccountUuid": uuid, "oauth:tokenCache": "djEw-token-\(secret)"])
    }

    private func writeConfig(_ config: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: config).write(to: session.configURL)
    }

    private func cookie(host: String, name: String, secret: String) throws {
        try sql("INSERT INTO cookies VALUES(1,'\(host)','','\(name)','',CAST('\(secret)' AS BLOB),'/',2,1,1,1,1,1,1,0,2,443,1,0,0)")
    }

    private func secrets() throws -> [String: String] {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(session.cookiesURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT name, encrypted_value FROM cookies", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bytes = Data(bytes: sqlite3_column_blob(stmt, 1), count: Int(sqlite3_column_bytes(stmt, 1)))
            out[String(cString: sqlite3_column_text(stmt, 0))] = String(decoding: bytes, as: UTF8.self)
        }
        return out
    }

    private func sql(_ statement: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(session.cookiesURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sql", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
