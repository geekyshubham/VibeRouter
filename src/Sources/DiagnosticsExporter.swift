import AppKit
import SwiftUI
import Yams

/// Collects what support needs into one zip, without keys, tokens or email addresses.
enum DiagnosticsExporter {
    struct Sources {
        var directory = LocalAPIKey.directory
        var logFolder = AppLog.folder
        var state = ""
        var health = HealthCheck.Context()
        var output = FileManager.default.temporaryDirectory
    }

    private static let maxLogBytes: UInt64 = 1024 * 1024

    static func export() async throws -> URL {
        var sources = Sources()
        sources.state = await MainActor.run { "\(ProxyController.shared.state)" }
        return try await export(sources)
    }

    static func export(_ sources: Sources) async throws -> URL {
        let checks = await HealthCheck.run(sources.health)
        return try await Task.detached(priority: .userInitiated) {
            AppLog.flush()
            let secrets = knownSecrets(in: sources.directory)
            let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).filter { $0.isNumber || $0 == "T" }
            let name = "VibeRouter-diagnostics-\(stamp)"
            let work = sources.output.appendingPathComponent(UUID().uuidString)
            let folder = work.appendingPathComponent(name)
            try PrivateFile.makeFolder(folder)
            defer { try? FileManager.default.removeItem(at: work) }

            func add(_ file: String, _ text: String) throws {
                try PrivateFile.write(Data(clean(text, secrets: secrets).utf8), to: folder.appendingPathComponent(file))
            }
            try add("system.txt", HealthCheck.systemDescription + "\nServer: \(sources.state)\nClient port: \(sources.health.clientPort)\n")
            try add("checks.txt", checks.map { "\($0.isOK ? "ok     " : "PROBLEM") \($0.name): \($0.detail)" }.joined(separator: "\n") + "\n")
            for file in ["config.yaml", "merged-config.yaml", ConsoleSettings.overlayFilename] {
                let url = sources.directory.appendingPathComponent(file)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                // A file that cannot be parsed cannot be cleaned either.
                let text = try ConsoleSettings.load(url).map { try Yams.dump(object: withoutSecrets($0), sortKeys: true) }
                try add(file, text ?? "This file is not valid YAML, so it was left out.\n")
            }
            for log in [sources.logFolder.appendingPathComponent("viberouter.1.log"), sources.logFolder.appendingPathComponent("viberouter.log"),
                        sources.directory.appendingPathComponent("logs/main.log")] {
                if let text = tail(of: log) { try add(log.lastPathComponent == "main.log" ? "backend.log" : log.lastPathComponent, text) }
            }

            let zip = sources.output.appendingPathComponent("\(name).zip")
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-c", "-k", "--keepParent", folder.path, zip.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            return zip
        }.value
    }

    // MARK: - Removing secrets

    /// Setting names stay, so support can see that a key is set.
    static func withoutSecrets(_ value: Any, name: String = "", isSecret: Bool = false) -> Any {
        let lowered = name.lowercased()
        let isSecret = isSecret || lowered == "headers"
        if let fields = ConfigComposer.stringKeyedDictionary(value) {
            return fields.reduce(into: [String: Any]()) { $0[$1.key] = withoutSecrets($1.value, name: $1.key, isSecret: isSecret) }
        }
        if let list = value as? [Any] { return list.map { withoutSecrets($0, name: name, isSecret: isSecret) } }
        guard let text = value as? String, !text.isEmpty else { return value }
        if isSecret || isSecretName(lowered) { return "<removed>" }
        // An address can carry a password or a token.
        if var link = URLComponents(string: text), link.scheme != nil, link.user != nil || link.query != nil {
            (link.user, link.password, link.query) = (nil, nil, nil)
            return link.string ?? "<removed>"
        }
        return text
    }

    private static func isSecretName(_ name: String) -> Bool {
        ["key", "token", "secret", "password", "cookie", "authorization", "credential", "session"].contains { name.contains($0) }
    }

    /// Every key and token in the settings folder. They are also searched for in the logs, where no
    /// setting name gives them away.
    static func knownSecrets(in directory: URL) -> [String] {
        var found: Set<String> = []
        func collect(_ value: Any, name: String) {
            if let fields = ConfigComposer.stringKeyedDictionary(value) {
                fields.forEach { collect($0.value, name: name == "headers" ? name : $0.key) }
            } else if let list = value as? [Any] {
                list.forEach { collect($0, name: name) }
            } else if let text = value as? String {
                if text.count >= 8, name == "headers" || isSecretName(name.lowercased()) { found.insert(text) }
                if let password = URLComponents(string: text)?.password, !password.isEmpty { found.insert(password) }
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            switch file.pathExtension {
            case "yaml": if let root = ConsoleSettings.load(file) { collect(root, name: "") }
            case "json":
                if let data = try? Data(contentsOf: file), let root = try? JSONSerialization.jsonObject(with: data) { collect(root, name: "") }
            case "txt":
                if let text = try? String(contentsOf: file, encoding: .utf8) { collect(text.trimmingCharacters(in: .whitespacesAndNewlines), name: "key") }
            default: break
            }
        }
        // The longest first, so a key that contains another one goes completely.
        return found.sorted { $0.count > $1.count }
    }

    static func clean(_ text: String, secrets: [String]) -> String {
        let known = secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: "<removed>") }
        return AppLog.redact(known).replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    private static func tail(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > maxLogBytes ? size - maxLogBytes : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        // The first line is cut, and half a key would not be recognised.
        return start == 0 ? text : text.firstIndex(of: "\n").map { String(text[text.index(after: $0)...]) }
    }
}

struct DiagnosticsButton: View {
    @State private var isExporting = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(isExporting ? "Exporting…" : "Export diagnostics") {
                isExporting = true
                problem = nil
                Task {
                    do {
                        let file = try await DiagnosticsExporter.export()
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    } catch {
                        problem = "Could not create the file: \(error.localizedDescription)"
                    }
                    isExporting = false
                }
            }
            .disabled(isExporting)
            .help("Creates a file to send to support. Keys, tokens and email addresses are removed.")
            if let problem {
                Text(problem).font(DS.Font.label).foregroundStyle(MenuBarDesign.danger)
            }
        }
    }
}
