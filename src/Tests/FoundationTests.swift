import XCTest
@testable import CLIProxyMenuBar

final class FoundationTests: XCTestCase {
    func testLogsNeverContainCredentialsOrEmails() {
        let secrets = ["sk-ant-abcdefghijklmnop", "ya29.abcdefghijklmnopqrst", "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig", "someone@example.com", "s3cretvalue99"]
        let line = AppLog.redact("Authorization: Bearer \(secrets[0]) token \(secrets[1]) jwt \(secrets[2]) for \(secrets[3]) at /cb?code=\(secrets[4])&x=1 \"refresh_token\":\"\(secrets[4])\"")
        for secret in secrets { XCTAssertFalse(line.contains(secret), line) }
        for text in ["GET /v1beta/models?key=plainsecret1 done", #"{\"api_key\":\"plainsecret1\"}"#, "x AIzaplainsecret1abcdefghijklmnopq y"] {
            XCTAssertFalse(AppLog.redact(text).contains("plainsecret1"), text)
        }
        // A backslash inside the value, early or late, must not end the match and leave the rest behind.
        for value in [#"ab\/plainsecret1"#, #"plain\\secret1tail"#, #"\u0041plainsecret1"#, #"plainsecret1\/tail"#] {
            for line in ["api_key=\(value) next", "\"api_key\":\"\(value)\"", #"{\"password\":\""# + value + #"\"}"#] {
                let redacted = AppLog.redact(line)
                XCTAssertFalse(redacted.contains("secret1") || redacted.contains("tail"), redacted)
            }
        }
        XCTAssertEqual(AppLog.redact("[ServerManager] state: running"), "[ServerManager] state: running")
        XCTAssertEqual(AppLog.redact("[ThinkingProxy] Listening on port 8317"), "[ThinkingProxy] Listening on port 8317")
    }

    func testSecretFileIsStableAndPrivate() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("key.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = SecretFile.loadOrCreate(at: url, prefix: "vr-")
        XCTAssertTrue(first.hasPrefix("vr-") && first.count == 67)
        XCTAssertEqual(SecretFile.loadOrCreate(at: url, prefix: "vr-"), first)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testRequestsAreNeverCachedOnDisk() {
        XCTAssertNil(AppHTTP.session.configuration.urlCache)
    }
}
