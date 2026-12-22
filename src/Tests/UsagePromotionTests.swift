import XCTest
@testable import CLIProxyMenuBar

final class UsagePromotionTests: XCTestCase {
    private func at(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    func testHolidayOfferPhasesFlipAtThePublishedTimes() throws {
        let offer = try XCTUnwrap(UsagePromotion.current(for: .claude, at: at("2026-12-22T12:00:00Z")))
        XCTAssertEqual(offer.phase(at: at("2026-12-21T10:59:59-08:00")), .upcoming)
        XCTAssertEqual(offer.phase(at: at("2026-12-21T11:00:00-08:00")), .active)
        XCTAssertEqual(offer.phase(at: at("2027-01-03T15:59:59-08:00")), .active)
        XCTAssertEqual(offer.phase(at: at("2027-01-03T16:00:00-08:00")), .ended)
        XCTAssertNotNil(offer.resetNote(at: at("2026-12-24T23:58:59-08:00")))
        XCTAssertNil(offer.resetNote(at: at("2026-12-24T23:59:00-08:00")))
    }

    func testOnlyTheRightProviderShowsItAndItDisappearsAWeekAfterEnding() {
        XCTAssertNil(UsagePromotion.current(for: .codex, at: at("2026-12-25T00:00:00Z")))
        XCTAssertNotNil(UsagePromotion.current(for: .claude, at: at("2027-01-10T23:59:00Z")))
        XCTAssertNil(UsagePromotion.current(for: .claude, at: at("2027-01-11T00:00:00Z")))
    }
}
