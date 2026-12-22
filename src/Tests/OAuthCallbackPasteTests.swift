import XCTest
@testable import CLIProxyMenuBar

final class OAuthCallbackPasteTests: XCTestCase {
    private let link = "https://accounts.google.com/o/oauth2/v2/auth?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A51121%2Foauth-callback&state=abc123"

    func testDeliversOnlyThisSignInsCallbackToLoopback() throws {
        let result = OAuthCallbackPaste.localTarget(
            pasted: " http://localhost:51121/oauth-callback?state=abc123&code=4%2Fxyz&scope=a+b ", authLink: link)
        let url = try result.get()
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(url.port, 51121)
        XCTAssertEqual(url.path, "/oauth-callback")
        XCTAssertEqual(url.query, "state=abc123&code=4%2Fxyz&scope=a+b")
    }

    func testRejectsForeignOrMalformedAddresses() {
        let cases: [(String, OAuthCallbackPaste.Failure)] = [
            ("not a url", .notCallback),
            ("https://evil.example:51121/oauth-callback?state=abc123&code=x", .notCallback),
            ("http://localhost:51121/oauth-callback?state=abc123", .notCallback),
            ("http://localhost:51121/oauth-callback?state=other&code=x", .otherSignIn),
            ("http://localhost:1455/oauth-callback?state=abc123&code=x", .otherSignIn),
            ("http://localhost:51121/elsewhere?state=abc123&code=x", .otherSignIn),
        ]
        for (pasted, expected) in cases {
            guard case .failure(let failure) = OAuthCallbackPaste.localTarget(pasted: pasted, authLink: link) else {
                return XCTFail("accepted \(pasted)")
            }
            XCTAssertEqual(failure, expected, pasted)
        }
    }
}
