import AppKit
import Darwin
import Foundation

/// What a switch would close, for the confirmation shown before it.
struct SwitchImpact: Equatable {
    /// The desktop app that reads this login. Nil when there is none.
    let appName: String?
    let appIsRunning: Bool
    /// Command-line sessions on the main login. They are never closed.
    let runningSessions: Int
    /// Apps and sessions with their own folder and login. A switch does not touch them.
    let isolatedSessions: Int
    var willRestartApp = true

    /// Nil when nothing closes.
    var summary: String? {
        guard let appName, appIsRunning, willRestartApp else { return nil }
        let kept: String
        switch runningSessions {
        case 0: kept = ""
        case 1: kept = " Your terminal session stays open and uses the new account after you restart it."
        default: kept = " Your \(runningSessions) terminal sessions stay open and use the new account after you restart them."
        }
        return "\(appName) will close and open again." + kept
    }
}

/// The one desktop app a provider's switch may close: found by bundle ID, asked to quit the way the
/// user would, and never forced. Copies started with their own profile folder are left alone.
struct DesktopApp {
    let name: String
    let bundleIDs: [String]
    /// It writes its login back when it quits, so it has to be closed before the login is changed.
    let savesLoginOnQuit: Bool

    init?(for type: ServiceType) {
        switch type {
        case .codex: (name, bundleIDs, savesLoginOnQuit) = ("Codex", ["com.openai.codex"], false)
        case .claude: (name, bundleIDs, savesLoginOnQuit) = ("Claude", ClaudeDesktopSession.bundleIDs, true)
        case .antigravity:
            (name, bundleIDs, savesLoginOnQuit) = ("Antigravity", ["com.google.antigravity-ide", "com.google.antigravity"], true)
        case .cursor: (name, bundleIDs, savesLoginOnQuit) = ("Cursor", ["com.todesktop.230313mzl4w4u92"], true)
        default: return nil
        }
    }

    private var running: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            app.bundleIdentifier.map(bundleIDs.contains) == true && !app.isTerminated
                && !RunningProcess.isIsolatedApp(arguments: RunningProcess.arguments(of: app.processIdentifier).arguments)
        }
    }

    var isRunning: Bool { !running.isEmpty }

    /// Ask the app to quit and wait. Nil when it stays open, for example because it asks about
    /// unsaved work; otherwise the apps to open again.
    @MainActor
    func quit(waitingUpTo wait: TimeInterval = 15) async -> [URL]? {
        let apps = running
        for app in apps { app.terminate() }
        let deadline = Date().addingTimeInterval(wait)
        while apps.contains(where: { !$0.isTerminated }) {
            guard Date() < deadline else { return nil }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return apps.compactMap(\.bundleURL)
    }

    /// Open exactly what `quit` closed. True when it all came back.
    @MainActor
    static func open(_ urls: [URL]) async -> Bool {
        var opened = true
        for url in urls {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            // Without this macOS brings an isolated copy of the same app forward instead.
            configuration.createsNewApplicationInstance = true
            do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration) }
            catch { opened = false }
        }
        return opened
    }
}

/// One of the user's processes, read from the kernel so nothing has to be started to look.
struct RunningProcess {
    let pid: pid_t
    let parent: pid_t
    let path: String
    let arguments: [String]
    var environment: [String: String] = [:]

    /// The command-line tool this process is, by the name it was started with. Tools installed by
    /// version run a file called `2.1.0`, and Node tools run `node <script>`.
    var toolName: String {
        func base(_ path: String) -> String {
            let name = (path as NSString).lastPathComponent
            return name.hasSuffix(".js") ? String(name.dropLast(3)) : name
        }
        let started = base(arguments.first ?? path)
        if ["node", "bun"].contains(started) || ["node", "bun"].contains(base(path)), let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            return base(script)
        }
        return path.contains("/claude/versions/") ? "claude" : started
    }

    static func isIsolatedApp(arguments: [String]) -> Bool {
        arguments.contains { $0 == "--user-data-dir" || $0.hasPrefix("--user-data-dir=") }
    }

    /// Main and isolated sessions of a provider's command-line tool, plus isolated copies of its app.
    static func count(_ type: ServiceType, bundleIDs: [String], in processes: [RunningProcess], home: String,
                      bundleID: (String) -> String?) -> (main: Int, isolated: Int) {
        let tools: [ServiceType: (name: String, variable: String, folder: String)] = [
            .codex: ("codex", "CODEX_HOME", ".codex"), .claude: ("claude", "CLAUDE_CONFIG_DIR", ".claude"),
            .gemini: ("gemini", "GEMINI_CLI_HOME", ""), .antigravity: ("agy", "", ""), .kiro: ("kiro-cli", "", ""),
        ]
        let byID = Dictionary(processes.map { ($0.pid, $0) }) { first, _ in first }
        func ancestors(_ process: RunningProcess) -> [RunningProcess] {
            var found: [RunningProcess] = [], next = byID[process.parent]
            while let current = next, found.count < 64 { found.append(current); next = byID[current.parent] }
            return found
        }
        var main = 0, isolated = 0
        for process in processes {
            // Only an app's main process sits directly in Contents/MacOS; its helpers are nested bundles.
            if isIsolatedApp(arguments: process.arguments), let end = process.path.range(of: ".app/Contents/MacOS/"),
               !process.path[..<end.lowerBound].contains(".app/"), let id = bundleID(String(process.path[..<end.lowerBound]) + ".app"),
               bundleIDs.contains(id) {
                isolated += 1
                continue
            }
            guard let tool = tools[type], process.toolName == tool.name else { continue }
            let parents = ancestors(process)
            // The desktop app and VibeRouter run the same tools for themselves, and a tool starts copies of itself.
            if process.path.contains(".app/Contents/MacOS/") && !process.path.contains("CodexCLI.app") { continue }
            if parents.contains(where: { $0.path.contains(".app/Contents/MacOS/") && isProviderOrSelf($0.path, bundleIDs, bundleID)
                || $0.toolName == tool.name }) { continue }
            let folder = process.environment[tool.variable] ?? ""
            let standard = tool.folder.isEmpty ? home : home + "/" + tool.folder
            if folder.isEmpty || (folder as NSString).standardizingPath == standard { main += 1 } else { isolated += 1 }
        }
        return (main, isolated)
    }

    private static func isProviderOrSelf(_ path: String, _ bundleIDs: [String], _ bundleID: (String) -> String?) -> Bool {
        guard let end = path.range(of: ".app/Contents/MacOS/"), let id = bundleID(String(path[..<end.lowerBound]) + ".app") else { return false }
        return bundleIDs.contains(id) || id == Bundle.main.bundleIdentifier
    }

    // MARK: - Reading the process table

    static func all() -> [RunningProcess] {
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
        var size = 0
        guard sysctl(&query, 4, nil, &size, nil, 0) == 0 else { return [] }
        // Room for processes that start between the two calls.
        size += 64 * MemoryLayout<kinfo_proc>.stride
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&query, 4, &table, &size, nil, 0) == 0 else { return [] }
        return table.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { entry in
            let pid = entry.kp_proc.p_pid
            guard pid > 1 else { return nil }
            let details = arguments(of: pid)
            guard !details.path.isEmpty else { return nil }
            return RunningProcess(pid: pid, parent: entry.kp_eproc.e_ppid, path: details.path,
                                  arguments: details.arguments, environment: details.environment)
        }
    }

    static func arguments(of pid: pid_t) -> (path: String, arguments: [String], environment: [String: String]) {
        var query: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 4 else { return ("", [], [:]) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return ("", [], [:]) }
        return parse(Array(buffer.prefix(size)))
    }

    /// The count of arguments, the executable's path, padding, then the arguments and the environment.
    static func parse(_ buffer: [UInt8]) -> (path: String, arguments: [String], environment: [String: String]) {
        guard buffer.count > 4 else { return ("", [], [:]) }
        let count = Int(buffer[0]) | Int(buffer[1]) << 8 | Int(buffer[2]) << 16 | Int(buffer[3]) << 24
        var index = 4
        func next() -> String? {
            guard index < buffer.count, let end = buffer[index...].firstIndex(of: 0) else { return nil }
            defer { index = end + 1 }
            return String(decoding: buffer[index..<end], as: UTF8.self)
        }
        guard let path = next() else { return ("", [], [:]) }
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < count, let argument = next() { arguments.append(argument) }
        var environment: [String: String] = [:]
        while let entry = next(), !entry.isEmpty {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            environment[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
        }
        return (path, arguments, environment)
    }
}
