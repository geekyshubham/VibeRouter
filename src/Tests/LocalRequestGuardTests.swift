import XCTest
@testable import CLIProxyMenuBar

final class LocalRequestGuardTests: XCTestCase {
    func testOnlyLocalHostAndOriginAreAccepted() {
        for host in ["127.0.0.1:8317", "localhost", "LOCALHOST:8317", "[::1]:8317", "127.0.0.1"] {
            XCTAssertNil(LocalRequestGuard.refusal(headers: [("Host", host)]), host)
        }
        for host in ["evil.example:8317", "127.0.0.1.evil.example", "192.168.1.4:8317", "localhost.evil.example", ""] {
            XCTAssertNotNil(LocalRequestGuard.refusal(headers: [("host", host)]), host)
        }
        for origin in ["http://localhost:5173", "https://127.0.0.1", "vscode-webview://abc"] {
            XCTAssertNil(LocalRequestGuard.refusal(headers: [("Host", "localhost"), ("Origin", origin)]), origin)
        }
        for origin in ["https://evil.example", "null", "http://localhost.evil.example"] {
            XCTAssertNotNil(LocalRequestGuard.refusal(headers: [("Host", "localhost"), ("Origin", origin)]), origin)
        }
        XCTAssertNil(LocalRequestGuard.refusal(headers: []))
    }

    func testUnknownPathsNeverLeaveTheMac() {
        for ampEnabled in [false, true] {
            XCTAssertEqual(ProxyRoute.route("/v1/messages?beta=true", ampEnabled: ampEnabled), .backend("/v1/messages?beta=true"))
            XCTAssertEqual(ProxyRoute.route("/chat/completions", ampEnabled: ampEnabled), .backend("/v1/chat/completions"))
            XCTAssertEqual(ProxyRoute.route("/messages?beta=true", ampEnabled: ampEnabled), .backend("/v1/messages?beta=true"))
            XCTAssertEqual(ProxyRoute.route("/v1beta/models", ampEnabled: ampEnabled), .backend("/v1beta/models"))
            XCTAssertEqual(ProxyRoute.route("/provider/openai/v1/models", ampEnabled: ampEnabled), .backend("/api/provider/openai/v1/models"))
            XCTAssertEqual(ProxyRoute.route("/v0/management/auth-files", ampEnabled: ampEnabled), .management)
            XCTAssertEqual(ProxyRoute.route("/management.html", ampEnabled: ampEnabled), .console)
            XCTAssertEqual(ProxyRoute.route("/something/else", ampEnabled: ampEnabled), .unknown)
        }
        XCTAssertEqual(ProxyRoute.route("/api/threads/x", ampEnabled: true), .amp("/api/threads/x"))
        XCTAssertEqual(ProxyRoute.route("/api/threads/x", ampEnabled: false), .unknown)
    }

    func testAmpIsRelayedOnlyWhenItPointsHere() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertFalse(ProxyRoute.ampPointsHere(port: 8317, settings: file))
        try Data(#"{"amp.url":"http://localhost:8317"}"#.utf8).write(to: file)
        XCTAssertTrue(ProxyRoute.ampPointsHere(port: 8317, settings: file))
        try Data(#"{"amp.url":"https://ampcode.com"}"#.utf8).write(to: file)
        XCTAssertFalse(ProxyRoute.ampPointsHere(port: 8317, settings: file))
    }
}
