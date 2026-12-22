import AppKit
import Darwin

/// Why one of the two local servers could not start.
enum ServerStartError: Error, Equatable {
    case portInUse(Int)
    /// Ready to show.
    case failed(String)
}

/// The program that listens on a local port.
struct PortHolder: Equatable {
    let pid: pid_t
    /// Empty when macOS does not tell.
    let path: String

    /// The app's name when the program is part of one, else the name of the executable.
    var name: String {
        let parts = path.split(separator: "/")
        if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        return parts.last.map(String.init) ?? "process \(pid)"
    }

    static func isInUse(_ port: Int) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// Nil when nothing listens there, or when the program belongs to another user of this Mac.
    static func find(port: Int) -> PortHolder? {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]
        let output = Pipe()
        lsof.standardOutput = output
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        lsof.waitUntilExit()
        let pid = String(decoding: data, as: UTF8.self).split(separator: "\n")
            .first { $0.hasPrefix("p") }.flatMap { pid_t($0.dropFirst()) }
        return pid.map { PortHolder(pid: $0, path: LocalProcess.executablePath(of: $0) ?? "") }
    }

    /// Says who has the port and what to do about it.
    static func message(port: Int, holder: PortHolder?) -> String {
        let who = holder.map { "\($0.name) is" } ?? "Another program is"
        let next = port == ProxyPorts.backend
            ? "Quit it, then start VibeRouter again."
            : "Quit it, or choose another port in VibeRouter's settings, then start VibeRouter again."
        return "\(who) using port \(port), which VibeRouter needs. \(next)"
    }
}

/// Programs VibeRouter started. The process ID is kept in a file, so the next launch can stop one
/// that outlived a crash.
enum LocalProcess {
    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func save(_ pid: pid_t, to file: URL) {
        do { try PrivateFile.write(Data("\(pid)\n".utf8), to: file) }
        catch { NSLog("[Server] Could not save %@: %@", file.lastPathComponent, error.localizedDescription) }
    }

    /// Stops the program recorded in `file`, but only when that process ID still belongs to `executable`:
    /// macOS gives the number to something else after a while.
    static func stopLeftover(recordedIn file: URL, executable: URL) {
        defer { try? FileManager.default.removeItem(at: file) }
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        stopLeftover(pid, executable: executable)
    }

    @discardableResult
    static func stopLeftover(_ pid: pid_t, executable: URL) -> Bool {
        guard pid > 1, let path = executablePath(of: pid),
              URL(fileURLWithPath: path).resolvingSymlinksInPath() == executable.resolvingSymlinksInPath() else { return false }
        NSLog("[Server] Stopping %@ (%d), left over from an earlier run", executable.lastPathComponent, pid)
        stop(pid) { executablePath(of: pid) == path }
        return true
    }

    /// Asks a program to quit, and ends it when it has not done so after a few seconds.
    static func stop(_ pid: pid_t, grace: TimeInterval = 5, isRunning: () -> Bool) {
        kill(pid, SIGTERM)
        wait(upTo: grace) { !isRunning() }
        guard isRunning() else { return }
        NSLog("[Server] Process %d did not quit in time; ending it", pid)
        kill(pid, SIGKILL)
        wait(upTo: 2) { !isRunning() }
    }

    @discardableResult
    static func wait(upTo limit: TimeInterval, until isDone: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !isDone() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }
}

/// Passes a program's output to the log one line at a time.
final class LineLogger {
    private let lock = NSLock()
    private var rest = Data()
    private let write: (String) -> Void

    init(write: @escaping (String) -> Void) { self.write = write }

    func attach(to pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            append(data)
        }
    }

    /// Empty data is the end of the output.
    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        rest.append(data)
        // A line without an end must not grow for ever.
        while let end = rest.firstIndex(of: 0x0A) ?? (data.isEmpty || rest.count > 64 * 1024 ? rest.endIndex : nil) {
            let line = String(decoding: rest[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            rest = Data(rest[end...].dropFirst())
            if !line.isEmpty { write(line) }
            if rest.isEmpty { return }
        }
    }
}
