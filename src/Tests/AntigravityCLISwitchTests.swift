import XCTest
@testable import CLIProxyMenuBar

final class AntigravityCLISwitchTests: XCTestCase {
    private let expiry = Date(timeIntervalSince1970: 1_800_000_000)

    private func update(_ json: Any, refresh: String? = "1//new_refresh", idToken: String? = nil) -> [String: Any]? {
        let data = try! JSONSerialization.data(withJSONObject: json)
        guard let out = AntigravityCLIToken.update(
            data,
            accessToken: "ya29.new_access",
            refreshToken: refresh,
            idToken: idToken,
            email: "new@example.com",
            expiry: expiry
        ) else { return nil }
        return try? JSONSerialization.jsonObject(with: out) as? [String: Any]
    }

    func testGoOAuth2TokenShapeIsUpdatedAndExtraFieldsKept() throws {
        let out = try XCTUnwrap(update([
            "access_token": "ya29.old_access",
            "token_type": "Bearer",
            "refresh_token": "1//old_refresh",
            "expiry": "2026-01-01T00:00:00.123456+05:30",
            "client_id": "synthetic-client",
        ]))
        XCTAssertEqual(out["access_token"] as? String, "ya29.new_access")
        XCTAssertEqual(out["refresh_token"] as? String, "1//new_refresh")
        XCTAssertEqual(out["token_type"] as? String, "Bearer")
        XCTAssertEqual(out["client_id"] as? String, "synthetic-client")
        let parsed = ISO8601DateFormatter().date(from: try XCTUnwrap(out["expiry"] as? String))
        XCTAssertEqual(parsed, expiry)
    }

    func testNestedCamelCaseTokenWithMillisecondExpiry() throws {
        let out = try XCTUnwrap(update([
            "version": 2,
            "token": [
                "accessToken": "ya29.old",
                "refreshToken": "1//old",
                "expiresAt": 1_700_000_000_000,
                "email": "old@example.com",
            ],
        ]))
        let token = try XCTUnwrap(out["token"] as? [String: Any])
        XCTAssertEqual(out["version"] as? Int, 2)
        XCTAssertEqual(token["accessToken"] as? String, "ya29.new_access")
        XCTAssertEqual(token["refreshToken"] as? String, "1//new_refresh")
        XCTAssertEqual(token["expiresAt"] as? Int, 1_800_000_000_000)
        XCTAssertEqual(token["email"] as? String, "new@example.com")
    }

    func testStaleIDTokenFromPreviousAccountIsDropped() throws {
        let out = try XCTUnwrap(update(["access_token": "ya29.old", "id_token": "old.jwt.sig"], idToken: nil))
        XCTAssertNil(out["id_token"])
    }

    func testMissingRefreshKeepsExistingRefreshToken() throws {
        let out = try XCTUnwrap(update(["access_token": "ya29.old", "refresh_token": "1//keep"], refresh: nil))
        XCTAssertEqual(out["refresh_token"] as? String, "1//keep")
    }

    /// agy 1.5's go-keyring login: the email it reports sits beside the token, not inside it.
    private let agyStoredLogin: [String: Any] = [
        "auth_method": "consumer",
        "id_token_email": "old@example.com",
        "writer_id": "synthetic-writer",
        "token": [
            "access_token": "ya29.old",
            "refresh_token": "1//old",
            "token_type": "Bearer",
            "expiry": "2026-01-01T00:00:00Z",
        ],
    ]

    func testAgyReportedEmailFollowsTheSwitch() throws {
        let out = try XCTUnwrap(update(agyStoredLogin))
        XCTAssertEqual(out["id_token_email"] as? String, "new@example.com")
        XCTAssertEqual(out["auth_method"] as? String, "consumer")
        XCTAssertEqual(out["writer_id"] as? String, "synthetic-writer")
        let token = try XCTUnwrap(out["token"] as? [String: Any])
        XCTAssertEqual(token["access_token"] as? String, "ya29.new_access")
        XCTAssertNil(token["id_token_email"], "the email must not be copied into the token object")
    }

    func testAgyKeyringValueKeepsItsEncodingAndGetsTheNewEmail() throws {
        let stored = "go-keyring-base64:" + (try JSONSerialization.data(withJSONObject: agyStoredLogin)).base64EncodedString()
        let updated = try XCTUnwrap(AntigravityCLIToken.updateKeyringValue(
            stored, accessToken: "ya29.new", refreshToken: "1//new", idToken: nil,
            email: "new@example.com", expiry: expiry))
        XCTAssertTrue(updated.hasPrefix("go-keyring-base64:"))
        let snapshot = try XCTUnwrap(AntigravityCLIToken.snapshot(ofKeyringValue: updated))
        XCTAssertEqual(snapshot.email, "new@example.com")
        XCTAssertEqual(snapshot.refreshToken, "1//new")
    }

    func testEmailFallsBackToTheIDTokenClaim() throws {
        let claims = try JSONSerialization.data(withJSONObject: ["email": "claim@example.com"])
        let payload = claims.base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        let data = try JSONSerialization.data(withJSONObject: agyStoredLogin)
        let out = try XCTUnwrap(AntigravityCLIToken.update(
            data, accessToken: "ya29.new", refreshToken: nil, idToken: "e30.\(payload).sig",
            email: nil, expiry: expiry))
        XCTAssertEqual(AntigravityCLIToken.snapshot(of: out)?.email, "claim@example.com")
    }

    func testRenewalWithoutAnEmailLeavesTheStoredEmailAlone() throws {
        let data = try JSONSerialization.data(withJSONObject: agyStoredLogin)
        let out = try XCTUnwrap(AntigravityCLIToken.update(
            data, accessToken: "ya29.renewed", refreshToken: nil, idToken: nil, email: nil, expiry: expiry))
        XCTAssertEqual(AntigravityCLIToken.snapshot(of: out)?.email, "old@example.com")
    }

    func testUnrecognizedFormatsAreRejected() {
        XCTAssertNil(update(["something": "else"]))
        XCTAssertNil(AntigravityCLIToken.update(
            Data("not-json-opaque-blob".utf8),
            accessToken: "ya29.new",
            refreshToken: nil,
            idToken: nil,
            email: nil,
            expiry: expiry
        ))
    }
}
