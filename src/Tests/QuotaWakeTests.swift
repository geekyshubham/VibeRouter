import XCTest
@testable import CLIProxyMenuBar

final class QuotaWakeTests: XCTestCase {
    private func wake(
        _ type: ServiceType,
        payload: [String: Any] = ["access_token": "token-a", "account_id": "acct-a"],
        answer: @escaping (URLRequest) throws -> (Int, String)
    ) async -> (result: QuotaWakeService.WakeResult, requests: [URLRequest]) {
        var requests: [URLRequest] = []
        let result = await QuotaWakeService.wake(type: type, name: "a@example.com", payload: payload) { request in
            requests.append(request)
            let (status, body) = try answer(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        return (result, requests)
    }

    private func model(_ request: URLRequest) -> String {
        let json = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        return json?["model"] as? String ?? ""
    }

    func testAnAccountAtItsLimitIsNotReportedAsWoken() async {
        let answer = await wake(.codex) { _ in (429, #"{"error":{"type":"usage_limit_reached","resets_in_seconds":7200}}"#) }
        XCTAssertEqual(answer.result, .failure(message: "Codex did not start a new window: a@example.com is at its limit. It resets in about 2h."))
        XCTAssertEqual(answer.requests.count, 1, "Another model shares the same limit")
        // The backend answers 400 unless it streams and the input is a list.
        let body = (try? JSONSerialization.jsonObject(with: answer.requests[0].httpBody ?? Data())) as? [String: Any]
        XCTAssertTrue(body?["stream"] as? Bool == true)
        XCTAssertTrue(body?["input"] is [[String: Any]])

        let claude = await wake(.claude) { _ in (429, "") }
        XCTAssertEqual(claude.result, .failure(message: "\(ServiceType.claude.displayName) did not start a new window: a@example.com is at its limit."))
    }

    func testARefusalInsideASuccessfulStreamIsAFailure() {
        let limited = #"data: {"type":"response.created"}"# + "\n\n"
            + #"data: {"type":"response.failed","response":{"error":{"code":"usage_limit_reached","resets_in_seconds":600}}}"# + "\n\n"
        XCTAssertEqual(QuotaWakeService.outcome(status: 200, body: Data(limited.utf8)), .limited(resetsIn: 600))
        let failed = #"data: {"type":"response.failed","response":{"error":{"code":"server_error"}}}"#
        XCTAssertEqual(QuotaWakeService.outcome(status: 200, body: Data(failed.utf8)), .refused)
        let completed = #"data: {"type":"response.completed","response":{"error":null}}"#
        XCTAssertEqual(QuotaWakeService.outcome(status: 200, body: Data(completed.utf8)), .engaged)
        XCTAssertEqual(QuotaWakeService.outcome(status: 429, body: Data(), retryAfter: "90"), .limited(resetsIn: 90))
    }

    /// The local proxy chooses the account, so going through it could spend another one's quota.
    func testEveryRequestGoesToTheProviderWithThisAccountsLogin() async {
        for type in [ServiceType.codex, .claude, .antigravity, .gemini] {
            let answer = await wake(type) { _ in (503, "") }
            XCTAssertFalse(answer.requests.isEmpty)
            for request in answer.requests {
                XCTAssertEqual(request.url?.scheme, "https")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-a")
            }
            XCTAssertEqual(answer.result, .failure(message: "\(type.displayName) did not accept the request for a@example.com. Try again later."))
        }
        let signedOut = await wake(.codex, payload: [:]) { _ in (200, "") }
        XCTAssertTrue(signedOut.requests.isEmpty)
        XCTAssertEqual(signedOut.result, .failure(message: "Codex refused the login for a@example.com. Sign in again in Settings."))
    }

    func testTheNextModelIsTriedOnlyWhenTheModelIsRefused() async {
        let answer = await wake(.claude) { self.model($0) == "claude-haiku-5-5" ? (404, "") : (200, "{}") }
        XCTAssertEqual(answer.requests.map(model), ["claude-haiku-5-5", "claude-haiku-4-5"])
        if case .failure = answer.result { XCTFail("The second model answered") }

        let expired = await wake(.claude) { _ in (401, "") }
        XCTAssertEqual(expired.requests.count, 1)
        let offline = await wake(.codex) { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(offline.requests.count, 1)
        XCTAssertEqual(offline.result, .failure(message: "Could not reach Codex. Check your connection and try again."))
    }

    func testCloudCodeFallsBackToTheSecondHostWhenTheFirstIsDown() async {
        let answer = await wake(.antigravity) { $0.url?.host?.hasPrefix("daily-") == true ? (503, "") : (200, "{}") }
        XCTAssertEqual(answer.requests.count, 2)
        if case .failure = answer.result { XCTFail("The second host answered") }
    }
}
