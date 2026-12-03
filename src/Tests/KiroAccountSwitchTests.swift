import XCTest
@testable import CLIProxyMenuBar

final class KiroAccountSwitchTests: XCTestCase {
    func testProxyFollowsTheAccountTheUserSwitchedTo() async {
        let shubhamCLI = KiroAccountPool.Candidate(token: "synthetic-a", credential: .cliOIDC, refreshToken: "refresh-a")
        let shubhamFile = KiroAccountPool.Candidate(token: "synthetic-a", credential: .authFile("kiro-a.json"), refreshToken: "refresh-a")
        let arpanaFile = KiroAccountPool.Candidate(token: "synthetic-b", credential: .authFile("kiro-b.json"), refreshToken: "refresh-b")
        let arpanaCLI = KiroAccountPool.Candidate(token: "synthetic-b", credential: .cliOIDC, refreshToken: "refresh-b")
        let pool = KiroAccountPool()

        let before = await pool.select([shubhamCLI, shubhamFile, arpanaFile], model: "claude-opus-5.5", excluding: [])
        XCTAssertEqual(before?.token, "synthetic-a")
        await pool.succeeded(before!, model: "claude-opus-5.5")

        // Switching rewrites the kiro-cli login; the old account stays in the pool as an auth file.
        let after = await pool.select([arpanaCLI, shubhamFile, arpanaFile], model: "claude-opus-5.5", excluding: [])
        XCTAssertEqual(after?.token, "synthetic-b", "a manual switch must win over the remembered account")
    }

    func testFailoverStillSticksWhileTheChosenAccountIsUnchanged() async {
        let a = KiroAccountPool.Candidate(token: "synthetic-a", credential: .cliOIDC)
        let b = KiroAccountPool.Candidate(token: "synthetic-b", credential: .authFile("kiro-b.json"))
        let pool = KiroAccountPool()
        _ = await pool.select([a, b], model: "m", excluding: [])
        await pool.failed(a, model: "m", status: 429, message: "ThrottlingException")
        let fallback = await pool.select([a, b], model: "m", excluding: [])
        XCTAssertEqual(fallback?.token, "synthetic-b")
        await pool.succeeded(fallback!, model: "m")
        let later = await pool.select([a, b], model: "m", excluding: [], now: Date().addingTimeInterval(120))
        XCTAssertEqual(later?.token, "synthetic-b", "no flapping back after a short cooldown")
    }
}
