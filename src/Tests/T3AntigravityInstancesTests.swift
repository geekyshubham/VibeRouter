import XCTest
@testable import CLIProxyMenuBar

final class T3AntigravityInstancesTests: XCTestCase {
    // Gmail names have at least six characters, so nobody owns this address.
    func testMainProviderFollowsAgyAccountAndOldPerAccountProvidersRetireOnce() throws {
        let root: [String: Any] = ["keep": true, "providerInstances": [
            "antigravity": ["driver": "antigravity", "config": ["authMethod": "oauth-personal"]],
            "antigravity-vr-a-gmail-com": ["driver": "antigravity", "enabled": true],
            "codex": ["driver": "codex"],
        ]]
        let updated = try XCTUnwrap(T3AntigravityInstances.refreshedSettings(root: root, activeEmail: "a@gmail.com"))
        let instances = try XCTUnwrap(updated["providerInstances"] as? [String: [String: Any]])
        let main = try XCTUnwrap(instances["antigravity"])
        XCTAssertEqual(main["displayName"] as? String, "Antigravity · a@gmail.com")
        let env = try XCTUnwrap(main["environment"] as? [[String: Any]])
        XCTAssertEqual(env.first { $0["name"] as? String == T3AntigravityInstances.accountMarker }?["value"] as? String, "a@gmail.com")
        XCTAssertEqual(instances["antigravity-vr-a-gmail-com"]?["enabled"] as? Bool, false)
        XCTAssertNotNil(instances["codex"])
        XCTAssertEqual(updated["keep"] as? Bool, true)
        // Same account: nothing to write.
        XCTAssertNil(T3AntigravityInstances.refreshedSettings(root: updated, activeEmail: "a@gmail.com"))

        // Turning a retired provider back on sticks; a new account retags the main provider.
        var reenabled = instances
        var retired = try XCTUnwrap(reenabled["antigravity-vr-a-gmail-com"]); retired["enabled"] = true
        reenabled["antigravity-vr-a-gmail-com"] = retired
        let switched = try XCTUnwrap(T3AntigravityInstances.refreshedSettings(
            root: ["providerInstances": reenabled], activeEmail: "dev@example.com"))
        let after = try XCTUnwrap(switched["providerInstances"] as? [String: [String: Any]])
        XCTAssertEqual(after["antigravity-vr-a-gmail-com"]?["enabled"] as? Bool, true)
        XCTAssertEqual(after["antigravity"]?["displayName"] as? String, "Antigravity Team · dev@example.com")
        XCTAssertEqual((after["antigravity"]?["environment"] as? [[String: Any]])?.count, 1)
    }
}
