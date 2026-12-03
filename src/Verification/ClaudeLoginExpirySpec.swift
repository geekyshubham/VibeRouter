import Foundation

/// Run by scripts/verify-account-isolation.py against the built app module.
@main
struct ClaudeLoginExpirySpec {
    static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        typealias W = ClaudeLoginExpiryWatcher
        precondition(W.stage(expiresAt: now.addingTimeInterval(10 * 86400), now: now) == nil, "far off: quiet")
        precondition(W.stage(expiresAt: now.addingTimeInterval(2 * 86400), now: now) == .soon)
        precondition(W.stage(expiresAt: now.addingTimeInterval(3600), now: now) == .imminent)
        precondition(W.stage(expiresAt: now.addingTimeInterval(-60), now: now) == nil, "ended: Claude Code says so")

        let json = #"{"loggedIn":true,"authMethod":"claude.ai","email":"a@example.com","loginExpiresAt":"2027-01-01T07:52:09.252Z"}"#
        let status = W.parse(Data(json.utf8))!
        precondition(status.email == "a@example.com")
        precondition(status.expiresAt == Date(timeIntervalSince1970: 1_798_789_929.252))
        precondition(W.parse(Data(#"{"loggedIn":true,"authMethod":"api-key"}"#.utf8)) == nil, "API keys don't expire")
        precondition(W.parse(Data(#"{"loggedIn":false}"#.utf8)) == nil)
        precondition(W.parse(Data("not json".utf8)) == nil)

        let renewed = W.Status(email: "a@example.com", expiresAt: status.expiresAt.addingTimeInterval(29 * 86400))
        precondition(W.sentMarker(status: status, stage: .soon) != W.sentMarker(status: renewed, stage: .soon),
                     "a new sign-in warns again")
        precondition(W.sentMarker(status: status, stage: .soon) != W.sentMarker(status: status, stage: .imminent))
        print("ClaudeLoginExpirySpec: OK")
    }
}
