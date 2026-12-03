import Foundation

/// Claude Code sign-ins have a fixed lifetime (about four weeks). Renewing the token
/// does not extend it, so once it ends Claude Code stops with "Login reached its time
/// limit · Please run /login". Warn ahead of that, reading the end date from Claude
/// Code itself (`claude auth status --json`), so nothing here touches its tokens.
final class ClaudeLoginExpiryWatcher {
    static let shared = ClaudeLoginExpiryWatcher()

    struct Status: Equatable {
        let email: String?
        let expiresAt: Date
    }

    enum Stage: String {
        case soon      // three days or less left
        case imminent  // twelve hours or less left
    }

    static let soonWindow: TimeInterval = 3 * 24 * 3600
    static let imminentWindow: TimeInterval = 12 * 3600
    private static let checkInterval: TimeInterval = 6 * 3600
    private static let sentKey = "ClaudeLoginExpiryWatcher.sent"

    private var timer: Timer?
    private let queue = DispatchQueue(label: "com.viberouter.claude-login-expiry", qos: .utility)

    func start(notify: @escaping (_ title: String, _ body: String) -> Void) {
        guard timer == nil else { return }
        let check = { [weak self] in self?.check(notify: notify) }
        check()
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { _ in check() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func check(notify: @escaping (String, String) -> Void) {
        queue.async {
            guard let status = Self.currentStatus(),
                  let stage = Self.stage(expiresAt: status.expiresAt, now: Date())
            else { return }
            let key = Self.sentMarker(status: status, stage: stage)
            let defaults = UserDefaults.standard
            guard defaults.string(forKey: Self.sentKey + "." + stage.rawValue) != key else { return }
            defaults.set(key, forKey: Self.sentKey + "." + stage.rawValue)
            let (title, body) = Self.message(status: status, now: Date())
            DispatchQueue.main.async { notify(title, body) }
        }
    }

    // MARK: - Pure helpers

    static func stage(expiresAt: Date, now: Date) -> Stage? {
        let left = expiresAt.timeIntervalSince(now)
        if left <= 0 { return nil } // already ended: Claude Code says so itself
        if left <= imminentWindow { return .imminent }
        if left <= soonWindow { return .soon }
        return nil
    }

    /// One notification per sign-in per stage; a new /login gets a new end date.
    static func sentMarker(status: Status, stage: Stage) -> String {
        "\(status.email ?? "")|\(Int(status.expiresAt.timeIntervalSince1970))|\(stage.rawValue)"
    }

    static func message(status: Status, now: Date) -> (String, String) {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        let when = formatter.localizedString(for: status.expiresAt, relativeTo: now)
        let who = status.email.map { " (\($0))" } ?? ""
        return ("Claude Code sign-in ends \(when)",
                "Claude Code's login\(who) reaches its time limit \(when). Run /login in Claude Code to start a new sign-in before it does.")
    }

    static func parse(_ data: Data) -> Status? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["loggedIn"] as? Bool == true,
              json["authMethod"] as? String == "claude.ai",
              let raw = json["loginExpiresAt"] as? String
        else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        guard let date = withFraction.date(from: raw) ?? plain.date(from: raw) else { return nil }
        return Status(email: json["email"] as? String, expiresAt: date)
    }

    // MARK: - Claude Code

    /// The main Claude Code session's sign-in, as `claude auth status --json` reports it.
    static func currentStatus(timeout: TimeInterval = 20) -> Status? {
        guard let executable = ClaudeNativeSessionRefresh.claudeExecutable() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["auth", "status", "--json"]
        process.environment = ClaudeNativeSessionRefresh.environment(from: ProcessInfo.processInfo.environment)
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // `auth status` only reads; ending a stuck one closes the pipe and the read below.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return parse(data)
    }
}
