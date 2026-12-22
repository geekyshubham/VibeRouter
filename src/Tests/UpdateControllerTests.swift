import XCTest
@testable import CLIProxyMenuBar

final class UpdateControllerTests: XCTestCase {
    private func scratchDefaults() -> UserDefaults {
        let name = "viberouter-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func reply(_ json: String, status: Int = 200) -> (URLRequest) async throws -> (Data, URLResponse) {
        { request in (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!) }
    }

    func testVersionOrder() {
        let ascending = ["1.4.1", "1.5.0-rc.1", "1.5.0-rc.10", "1.5.0", "1.5.1", "1.10.0", "2.0.0"]
        for (index, version) in ascending.enumerated() {
            for (other, candidate) in ascending.enumerated() {
                XCTAssertEqual(UpdateController.isVersion(candidate, newerThan: version), other > index, "\(candidate) vs \(version)")
            }
        }
        XCTAssertFalse(UpdateController.isVersion("1.5", newerThan: "1.5.0"))
    }

    func testSparkleNeedsBothAFeedAndAKey() {
        XCTAssertFalse(UpdateController.hasFeed(["SUFeedURL": "", "SUPublicEDKey": ""]))
        XCTAssertFalse(UpdateController.hasFeed(["SUFeedURL": "https://example.com/appcast.xml"]))
        XCTAssertFalse(UpdateController.hasFeed(["SUFeedURL": "http://example.com/appcast.xml", "SUPublicEDKey": "key"]))
        XCTAssertTrue(UpdateController.hasFeed(["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": "key"]))
    }

    func testReleaseLinkMustBeOnGitHub() {
        let good = UpdateController.release(from: Data(#"{"tag_name":"v1.6.0","html_url":"https://github.com/Geekyshubham/VibeRouter/releases/tag/v1.6.0"}"#.utf8))
        XCTAssertEqual(good?.version ?? "", "1.6.0")
        XCTAssertEqual(good?.page.lastPathComponent ?? "", "v1.6.0")
        let foreign = UpdateController.release(from: Data(#"{"tag_name":"v1.6.0","html_url":"https://example.com/download"}"#.utf8))
        XCTAssertEqual(foreign?.page ?? URL(string: "about:blank")!, UpdateController.releasesPage)
        XCTAssertNil(UpdateController.release(from: Data("{}".utf8))?.version)
    }

    @MainActor
    func testGitHubCheckOffersOnlyNewerVersions() async {
        let updates = UpdateController(bundleInfo: ["CFBundleShortVersionString": "1.5.0"], defaults: scratchDefaults())
        XCTAssertFalse(updates.canSelfUpdate)
        await updates.checkGitHub(fetch: reply(#"{"tag_name":"v1.6.0"}"#))
        XCTAssertEqual(updates.available ?? "", "1.6.0")
        // A failed check must not hide an update that was already found.
        await updates.checkGitHub(fetch: reply("rate limited", status: 403))
        XCTAssertEqual(updates.available ?? "", "1.6.0")
        XCTAssertEqual(updates.status, .failed)
        await updates.checkGitHub(fetch: reply(#"{"tag_name":"v1.4.1"}"#))
        XCTAssertNil(updates.available)
        XCTAssertEqual(updates.status, .upToDate)
    }
}
