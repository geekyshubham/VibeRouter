import XCTest
@testable import CLIProxyMenuBar

final class DiagnosticsExporterTests: XCTestCase {
    func testPlantedSecretsDoNotAppearInTheExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostics-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("settings"), logs = root.appendingPathComponent("logs"), output = root.appendingPathComponent("out")
        for directory in [folder, logs, output] { try PrivateFile.makeFolder(directory) }
        defer { try? FileManager.default.removeItem(at: root) }

        // Shapes the log filter alone would not recognise.
        let secrets = ["plainlocalkey0001", "managementkey0002", "providerkey-0003", "headervalue-0004", "proxypassword5", "accesstoken 0006", "refresh/token+0007", "ampkey0008", "person@example.com"]
        let write = { (name: String, text: String) in try PrivateFile.write(Data(text.utf8), to: folder.appendingPathComponent(name)) }
        try write("local-api-key.txt", secrets[0] + "\n")
        try write("management-key.txt", secrets[1] + "\n")
        try write("merged-config.yaml", """
        auth-dir: ~/.cli-proxy-api
        debug: true
        api-keys: ["\(secrets[0])"]
        remote-management: {secret-key: "\(secrets[1])"}
        proxy-url: "http://user:\(secrets[4])@127.0.0.1:1080"
        ampcode: {upstream-api-key: "\(secrets[7])"}
        openai-compatibility:
          - name: example-ai
            base-url: https://api.example.com/v1
            headers: {X-Custom: "\(secrets[3])"}
            api-key-entries: [{api-key: "\(secrets[2])"}]
        """)
        try write("config.yaml", "api-keys: [\(secrets[0])\n  broken")
        try write("claude-a.json", #"{"type":"claude","email":"person@example.com","access_token":"\#(secrets[5])","nested":{"refresh_token":"\#(secrets[6])"}}"#)
        try PrivateFile.write(Data((["[Proxy] id=1 POST /v1/messages status=200"] + secrets.map { "leaked \($0) here" }).joined(separator: "\n").utf8), to: logs.appendingPathComponent("viberouter.log"))

        let health = HealthCheck.Context(
            directory: folder, clientPort: Int(LocalSocket.freePort()), backendPort: Int(LocalSocket.freePort()), accessKey: secrets[0],
            needsSignIn: { _ in "Your login ended for person@example.com" }, findHolder: { _ in nil }
        )
        let sources = DiagnosticsExporter.Sources(directory: folder, logFolder: logs, state: "running", health: health, output: output)
        let zip = try await DiagnosticsExporter.export(sources)
        XCTAssertEqual(zip.pathExtension, "zip")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [zip.lastPathComponent], "no unpacked copy stays behind")

        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", zip.path, output.path]
        try unpack.run()
        unpack.waitUntilExit()
        let unpacked = zip.deletingPathExtension()
        var all = ""
        for name in try FileManager.default.contentsOfDirectory(atPath: unpacked.path).sorted() {
            all += "== \(name)\n" + (try String(contentsOf: unpacked.appendingPathComponent(name), encoding: .utf8)) + "\n"
        }
        for secret in secrets { XCTAssertFalse(all.contains(secret), "\(secret) is in the export") }
        XCTAssertFalse(all.contains(NSHomeDirectory()), "the user name is in the export")
        for expected in ["== system.txt", "== checks.txt", "== merged-config.yaml", "== viberouter.log", "debug: true", "example-ai", "https://api.example.com/v1",
                         "Server: running", "macOS", "PROBLEM proxy", "PROBLEM config.yaml_format", "POST /v1/messages status=200", "not valid YAML"] {
            XCTAssertTrue(all.contains(expected), "\(expected) is missing from:\n\(all)")
        }
    }

    func testHealthCheckReadsTheRealAnswer() async throws {
        let server = LocalSocket.Server { socket, request in
            let isAllowed = String(decoding: request, as: UTF8.self).contains("Bearer right-key") || String(decoding: request, as: UTF8.self).contains("/healthz")
            socket.send("HTTP/1.1 \(isAllowed ? "200 OK" : "401 Unauthorized")\r\nContent-Length: 2\r\n\r\n{}")
        }
        defer { server.stop() }
        for (key, isOK) in [("right-key", true), ("wrong-key", false)] {
            let checks = await HealthCheck.run(HealthCheck.Context(
                directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), clientPort: Int(server.port), backendPort: Int(server.port),
                accessKey: key, needsSignIn: { _ in nil }, findHolder: { _ in PortHolder(pid: 1, path: "/Applications/VibeRouter.app/x") }
            ))
            XCTAssertEqual(checks.first { $0.name == "proxy" }?.isOK, isOK)
            XCTAssertEqual(checks.first { $0.name == "backend" }?.isOK, true)
        }
    }

    func testTheConsoleOpensWithATicketOrAsAPlainPage() async throws {
        let server = LocalSocket.Server { socket, request in
            let text = String(decoding: request, as: UTF8.self)
            let isAllowed = text.hasPrefix("POST /v0/management/login-ticket ") && text.contains("Bearer right-key")
            let body = isAllowed ? #"{"ticket":"a+b/c="}"# : "{}"
            socket.send("HTTP/1.1 \(isAllowed ? "200 OK" : "404 Not Found")\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        }
        defer { server.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/management.html"))
        let signedIn = await ConsoleOpener.signedInURL(page: page, key: "right-key")
        XCTAssertEqual(signedIn.absoluteString, page.absoluteString + "#ticket=a%2Bb%2Fc%3D")
        let plain = await ConsoleOpener.signedInURL(page: page, key: "wrong-key")
        XCTAssertEqual(plain, page)
    }
}
