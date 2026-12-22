import XCTest
@testable import CLIProxyMenuBar

final class UsagePollerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func quota(_ id: String = "claude", at date: Date) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(id: id, providerID: "claude", source: "Claude OAuth",
                              windows: [RateWindow(usedPercent: 49, label: "Weekly")], updatedAt: date)
    }

    func testCachedQuotaAndCooldownKeepLastKnownWindows() async {
        let poller = UsagePoller()
        let original = quota(at: now)
        _ = await poller.fetch(key: "a", now: now) { .init(snapshot: original) }
        let cached = await poller.fetch(key: "a", now: now.addingTimeInterval(299)) {
            XCTFail("Auth-file events must not bypass the polling interval")
            return .init(snapshot: original)
        }
        XCTAssertEqual(cached, original)
        let throttled = await poller.fetch(key: "a", now: now.addingTimeInterval(300)) {
            .init(snapshot: .empty(authAccountID: "claude", providerID: "claude"), rateLimited: true, retryAfter: "900")
        }
        XCTAssertEqual(throttled.windows, original.windows)
        XCTAssertEqual(throttled.updatedAt, original.updatedAt)
        XCTAssertTrue(throttled.isStale)
        XCTAssertTrue(throttled.lastError?.contains("check less often") == true)
        let duringCooldown = await poller.fetch(key: "a", now: now.addingTimeInterval(1199)) {
            XCTFail("Retry-After must be honored")
            return .init(snapshot: original)
        }
        XCTAssertEqual(duringCooldown, throttled)
        let recovered = await poller.fetch(key: "a", now: now.addingTimeInterval(1200)) { .init(snapshot: original) }
        XCTAssertNil(recovered.errorMessage)
        XCTAssertFalse(recovered.isStale)
    }

    func testZeroRetryAfterStillBacksOffAndAccountIsIsolated() async {
        let poller = UsagePoller()
        let failure = UsagePoller.Response(snapshot: .empty(authAccountID: "a", providerID: "claude"),
                                                rateLimited: true, retryAfter: "0")
        _ = await poller.fetch(key: "a", now: now) { failure }
        _ = await poller.fetch(key: "a", now: now.addingTimeInterval(299)) {
            XCTFail("A zero header must not cause an immediate retry")
            return failure
        }
        _ = await poller.fetch(key: "a", now: now.addingTimeInterval(300)) { failure }
        _ = await poller.fetch(key: "a", now: now.addingTimeInterval(899)) {
            XCTFail("Repeated 429s must increase the cooldown")
            return failure
        }
        let other = quota("b", at: now)
        let result = await poller.fetch(key: "b", now: now) { .init(snapshot: other) }
        XCTAssertEqual(result, other)
    }

    func testConcurrentFetchesShareOneRequest() async {
        let poller = UsagePoller()
        let counter = RequestCounter()
        let snapshot = quota(at: now)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    _ = await poller.fetch(key: "same") {
                        await counter.increment()
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        return .init(snapshot: snapshot)
                    }
                }
            }
        }
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }

    func testAuthRejectionAllowsRetryWithNewCredentials() async {
        let poller = UsagePoller()
        _ = await poller.fetch(key: "a", now: now) {
            .init(snapshot: .empty(authAccountID: "a", providerID: "claude", error: "Access token expired"))
        }
        let refreshed = quota(at: now)
        let result = await poller.fetch(key: "a", now: now) { .init(snapshot: refreshed) }
        XCTAssertEqual(result, refreshed)
    }

    func testRetryAfterParsesSecondsAndHTTPDate() {
        XCTAssertEqual(UsagePoller.retryDelay(" 900 ", now: now), 900)
        XCTAssertEqual(UsagePoller.retryDelay("-1", now: now), 0)
        XCTAssertEqual(UsagePoller.retryDelay("nan", now: now), 0)
        XCTAssertEqual(UsagePoller.retryDelay("garbage", now: now), 0)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        XCTAssertEqual(UsagePoller.retryDelay(formatter.string(from: now.addingTimeInterval(600)), now: now), 600)
    }

    func testLastSuccessfulQuotaSurvivesRestartAndFailedChecks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheFile = directory.appendingPathComponent("claude-usage.json")
        let original = quota(at: now)
        let first = UsagePoller(cacheFile: cacheFile)
        _ = await first.fetch(key: "a", now: now) { .init(snapshot: original) }
        let restarted = UsagePoller(cacheFile: cacheFile)
        let offline = await restarted.fetch(key: "a", now: now.addingTimeInterval(300)) {
            .init(snapshot: .empty(authAccountID: "claude", providerID: "claude", error: "Network unavailable"))
        }
        XCTAssertEqual(offline.windows, original.windows, "Any failure keeps the last good limits, not only a slow-down")
        XCTAssertEqual(offline.updatedAt, original.updatedAt)
        XCTAssertEqual(offline.lastError, "Network unavailable")
        XCTAssertTrue(offline.isStale)
        let throttled = await restarted.fetch(key: "a", now: now.addingTimeInterval(301)) {
            .init(snapshot: .empty(authAccountID: "claude", providerID: "claude"), rateLimited: true)
        }
        XCTAssertEqual(throttled.windows, original.windows)
        XCTAssertEqual(throttled.updatedAt, original.updatedAt)
        XCTAssertTrue(throttled.lastError?.contains("Next check after ") == true)
        let other = await restarted.fetch(key: "b", now: now) {
            .init(snapshot: .empty(authAccountID: "other", providerID: "claude"), rateLimited: true)
        }
        XCTAssertTrue(other.windows.isEmpty)
        XCTAssertNil(other.updatedAt)
        XCTAssertFalse(other.isStale, "There is nothing old to show")
    }

    func testSlowDownFromAnyRequestOfTheCheckStopsTheNextOnes() async {
        let session = StubbedUsageServer.session(status: 429, headers: ["Retry-After": "1200"])
        StubbedUsageServer.requests = 0
        let poller = UsagePoller()
        let url = URL(string: "https://limits.example.com/usage")!
        let result = await poller.fetch(key: "codex:a", interval: 0, now: now) {
            _ = try? await UsageHTTP.data(for: URLRequest(url: url), session: session)
            _ = try? await UsageHTTP.data(for: URLRequest(url: url), session: session)
            return .init(snapshot: .empty(authAccountID: "codex", providerID: "codex", error: "Could not fetch"))
        }
        XCTAssertEqual(StubbedUsageServer.requests, 1, "The second address must not be tried after a slow-down")
        XCTAssertTrue(result.lastError?.contains("check less often") == true)
        _ = await poller.fetch(key: "codex:a", interval: 0, now: now.addingTimeInterval(1199)) {
            XCTFail("Every provider's Retry-After must be honoured")
            return .init(snapshot: .empty(authAccountID: "codex", providerID: "codex"))
        }
    }

    func testRefusedSideRequestKeepsTheFreshLimits() async {
        let poller = UsagePoller()
        let fresh = quota(at: now)
        let result = await poller.fetch(key: "a", now: now) { .init(snapshot: fresh, rateLimited: true) }
        XCTAssertEqual(result, fresh)
    }

    func testRemovedAccountIsForgotten() async {
        let poller = UsagePoller()
        let original = quota(at: now)
        _ = await poller.fetch(key: "gone.json:x", interval: 0, now: now) { .init(snapshot: original) }
        await poller.forgetAccounts(except: ["kept.json"])
        let result = await poller.fetch(key: "gone.json:x", interval: 0, now: now) {
            .init(snapshot: .empty(authAccountID: "gone.json", providerID: "claude", error: "Offline"))
        }
        XCTAssertTrue(result.windows.isEmpty)
    }

    func testHourlyDetailsAreReadOnceAnHourAndSurviveAFailure() async {
        let details = HourlyUsageDetails()
        let counter = RequestCounter()
        for minute in [0, 5, 55] {
            let value: Int? = await details.value("resets", now: now.addingTimeInterval(Double(minute) * 60)) {
                await counter.increment()
                return 3
            }
            XCTAssertEqual(value, 3)
        }
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
        let kept: Int? = await details.value("resets", now: now.addingTimeInterval(3601)) { nil }
        XCTAssertEqual(kept, 3)
    }
}

private final class StubbedUsageServer: URLProtocol {
    static var status = 200
    static var headers: [String: String] = [:]
    static var requests = 0

    static func session(status: Int, headers: [String: String]) -> URLSession {
        self.status = status
        self.headers = headers
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedUsageServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: Self.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor RequestCounter {
    var value = 0
    func increment() { value += 1 }
}
