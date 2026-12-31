import XCTest
@testable import CLIProxyMenuBar

/// The proxy on a free port in front of a fake backend. Nothing here reaches the real ports.
final class ProxyServerTests: XCTestCase {
    private static let key = "vr-test-key"
    private static let chat = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\n"

    private func withProxy(
        timeouts: ThinkingProxy.Timeouts = .init(), shared: Bool = false, backend: LocalSocket.Server?,
        _ body: (UInt16, ThinkingProxy) async throws -> Void
    ) async throws {
        let port = LocalSocket.freePort()
        let access = CallerAccess(localKey: { Self.key }, acceptsShared: { shared }, userKeys: { ["user-key"] })
        let proxy = ThinkingProxy(proxyPort: port, targetPort: backend?.port ?? LocalSocket.freePort(), access: access, ampEnabled: { false }, timeouts: timeouts)
        proxy.remote = { nil }
        let started: Result<Void, ServerStartError> = await withCheckedContinuation { next in proxy.start { next.resume(returning: $0) } }
        try started.get()
        do { try await body(port, proxy) } catch { proxy.stop(); backend?.stop(); throw error }
        proxy.stop()
        backend?.stop()
    }

    private func send(_ text: String, body: Data = Data(), to port: UInt16) async -> String {
        await Task.detached {
            let socket = LocalSocket(port: port)
            defer { socket.close() }
            socket.send(Data(text.utf8) + body)
            return String(decoding: socket.readAll(), as: UTF8.self)
        }.value
    }

    private static func ok(_ text: String = "{}") -> (LocalSocket, Data) -> Void {
        { socket, _ in socket.send("HTTP/1.1 200 OK\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)") }
    }

    func testEveryRouteNeedsAKey() async throws {
        let backend = LocalSocket.Server(Self.ok(#"{"object":"list","data":[{"id":"gpt-6"}]}"#))
        try await withProxy(backend: backend) { port, proxy in
            proxy.vercelConfig = VercelGatewayConfig(enabled: true, apiKey: "synthetic-vercel")
            let kiro = #"{"model":"kiro/auto","messages":[]}"#, claude = #"{"model":"claude-opus-5-5","messages":[]}"#
            for body in [kiro, claude] {
                let answer = await self.send("POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nx-api-key: wrong\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)", to: port)
                XCTAssertTrue(answer.hasPrefix("HTTP/1.1 401"), answer)
                XCTAssertTrue(answer.contains(#""type":"authentication_error""#), "Anthropic format: \(answer)")
                XCTAssertTrue(answer.contains("connect the tool again"), answer)
            }
            let openAI = await self.send(Self.chat + "Content-Length: 2\r\n\r\n{}", to: port)
            XCTAssertTrue(openAI.hasPrefix("HTTP/1.1 401"), openAI)
            XCTAssertFalse(openAI.contains(#""type":"error""#), "OpenAI format: \(openAI)")
            let shared = await self.send("GET /v1/models HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer viberouter\r\n\r\n", to: port)
            XCTAssertTrue(shared.hasPrefix("HTTP/1.1 401"), "the shared key is off: \(shared)")
            XCTAssertTrue(backend.requests.isEmpty, "nothing reached the backend")

            for header in ["Authorization: Bearer \(Self.key)", "x-api-key: \(Self.key)", "x-goog-api-key: \(Self.key)", "Authorization: bearer user-key"] {
                let answer = await self.send("GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\(header)\r\n\r\n", to: port)
                XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200"), "\(header): \(answer)")
                XCTAssertTrue(answer.contains("gpt-6"), answer)
            }
        }
    }

    func testTheConsoleCanCallTheProxyAndReadItsErrors() async throws {
        try await withProxy(backend: nil) { port, _ in
            let origin = "Host: localhost:\(port)\r\nOrigin: http://127.0.0.1:8318\r\n"
            let allowed = "Access-Control-Allow-Origin: http://127.0.0.1:8318\r\n"
            let preflight = await self.send("OPTIONS /v1/chat/completions HTTP/1.1\r\n\(origin)Access-Control-Request-Method: POST\r\nAccess-Control-Request-Headers: authorization,content-type\r\n\r\n", to: port)
            XCTAssertTrue(preflight.hasPrefix("HTTP/1.1 200") && preflight.contains(allowed), preflight)
            XCTAssertTrue(preflight.contains("Access-Control-Allow-Headers: authorization,content-type\r\n"), preflight)
            for (key, status) in [("wrong", 401), (Self.key, 503)] {
                let answer = await self.send("GET /v1/models HTTP/1.1\r\n\(origin)Authorization: Bearer \(key)\r\n\r\n", to: port)
                XCTAssertTrue(answer.hasPrefix("HTTP/1.1 \(status)") && answer.contains(allowed), answer)
            }
            let foreign = await self.send("OPTIONS /v1/models HTTP/1.1\r\nHost: localhost\r\nOrigin: https://example.com\r\nAccess-Control-Request-Method: GET\r\n\r\n", to: port)
            XCTAssertTrue(foreign.hasPrefix("HTTP/1.1 403") && !foreign.contains("Access-Control"), foreign)
        }
        let head = "HTTP/1.1 200 OK\r\nA: b\r\n\r\n"
        XCTAssertEqual(ThinkingProxy.readableByLocalPages(head), "HTTP/1.1 200 OK\r\nA: b\r\nAccess-Control-Allow-Origin: *\r\n\r\n")
        XCTAssertEqual(ThinkingProxy.readableByLocalPages(ThinkingProxy.readableByLocalPages(head)), ThinkingProxy.readableByLocalPages(head))
    }

    func testAnAmpKeyReachesAmpAndVibeRoutersKeysDoNot() {
        let access = CallerAccess(localKey: { Self.key }, acceptsShared: { false }, userKeys: { ["user-key", "sgamp_user_1"] })
        XCTAssertTrue(access.allows([("Authorization", "Bearer sgamp_user_1")]))
        XCTAssertFalse(access.isOwnKey("sgamp_user_1"))
        for key in [Self.key, "user-key", LocalAPIKey.legacyShared] { XCTAssertTrue(access.isOwnKey(key), key) }
    }

    // MARK: - With a server

    private static func serverAt(_ port: UInt16) -> ServerConnection {
        ServerConnection(address: URL(string: "http://127.0.0.1:\(port)")!, consoleKey: "console", accessKey: "vr-on-server", name: "pi")
    }

    func testTheServerAnswersWithItsOwnKey() async throws {
        let backend = LocalSocket.Server(Self.ok(#"{"here":true}"#))
        let server = LocalSocket.Server { socket, request in
            let isList = String(decoding: request, as: UTF8.self).hasPrefix("GET /v1/models")
            Self.ok(isList ? #"{"object":"list","data":[{"id":"only-on-the-server"}]}"# : #"{"there":true}"#)(socket, request)
        }
        defer { server.stop() }
        try await withProxy(backend: backend) { port, proxy in
            proxy.remote = { Self.serverAt(server.port) }
            for body in [#"{"model":"kiro/auto","messages":[]}"#, #"{"model":"gpt-6","messages":[]}"#] {
                let answer = await self.send("POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nOrigin: http://localhost:3000\r\nx-api-key: \(Self.key)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)", to: port)
                XCTAssertTrue(answer.contains(#"{"there":true}"#), answer)
                XCTAssertTrue(answer.contains("Access-Control-Allow-Origin"), "a local page can read it: \(answer)")
            }
            let models = await self.send("GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: \(Self.key)\r\n\r\n", to: port)
            XCTAssertTrue(models.contains("only-on-the-server"), models)
            XCTAssertTrue(backend.requests.isEmpty)
            XCTAssertEqual(server.requests.count, 3)
            for request in server.requests.map({ String(decoding: $0, as: UTF8.self) }) {
                XCTAssertTrue(request.contains("Authorization: Bearer vr-on-server\r\n"), request)
                XCTAssertFalse(request.contains(Self.key) || request.contains("localhost:3000"), request)
            }
            let refused = await self.send("GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: wrong\r\n\r\n", to: port)
            XCTAssertTrue(refused.hasPrefix("HTTP/1.1 401"), "the server's key is only used for this Mac's own tools: \(refused)")
        }
    }

    func testThisMacAnswersWhenTheServerIsGone() async throws {
        let backend = LocalSocket.Server(Self.ok(#"{"object":"list","data":[{"id":"here"}]}"#))
        try await withProxy(backend: backend) { port, proxy in
            let gone = LocalSocket.freePort()
            let failures = Counter()
            proxy.remote = { Self.serverAt(gone) }
            proxy.remoteFailed = { failures.add() }
            for request in ["GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: \(Self.key)\r\n\r\n",
                            Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}"] {
                let start = Date()
                let answer = await self.send(request, to: port)
                XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200") && answer.contains("here"), answer)
                XCTAssertLessThan(Date().timeIntervalSince(start), 3)
            }
            XCTAssertEqual(failures.count, 2)
            XCTAssertEqual(backend.requests.count, 2)
        }
    }

    func testThisMacAnswersWhenOnlyTailscaleIsLeftOnTheServer() async throws {
        let backend = LocalSocket.Server(Self.ok(#"{"here":true}"#))
        let server = LocalSocket.Server { socket, _ in socket.send("HTTP/1.1 502 Bad Gateway\r\nDate: Mon, 28 Dec 2026 19:09:48 GMT\r\nContent-Length: 0\r\n\r\n") }
        defer { server.stop() }
        try await withProxy(backend: backend) { port, proxy in
            proxy.remote = { Self.serverAt(server.port) }
            let answer = await self.send(Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}", to: port)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200") && answer.contains("here"), answer)
        }
    }

    func testAnErrorOfTheServerIsPassedOn() async throws {
        let backend = LocalSocket.Server(Self.ok())
        let server = LocalSocket.Server { socket, _ in socket.send("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 2\r\n\r\n{}") }
        defer { server.stop() }
        try await withProxy(backend: backend) { port, proxy in
            proxy.remote = { Self.serverAt(server.port) }
            let answer = await self.send(Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}", to: port)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 429"), answer)
            XCTAssertTrue(backend.requests.isEmpty, "a request is never sent twice")
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    func testTheSharedKeyWorksWhileItIsAccepted() async throws {
        try await withProxy(shared: true, backend: LocalSocket.Server(Self.ok())) { port, _ in
            let answer = await self.send(Self.chat + "Authorization: Bearer viberouter\r\nContent-Length: 2\r\n\r\n{}", to: port)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200"), answer)
        }
    }

    func testAStoppedBackendIsReportedAtOnce() async throws {
        try await withProxy(backend: nil) { port, _ in
            for request in ["GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: \(Self.key)\r\n\r\n",
                            Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}"] {
                let start = Date()
                let answer = await self.send(request, to: port)
                XCTAssertTrue(answer.hasPrefix("HTTP/1.1 503"), answer)
                XCTAssertTrue(answer.contains("VibeRouter's server is not running"), answer)
                XCTAssertLessThan(Date().timeIntervalSince(start), 3)
            }
        }
    }

    func testTheModelListPassesOnTheBackendsError() async throws {
        let backend = LocalSocket.Server { socket, _ in
            socket.send("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 15\r\n\r\n{\"error\":\"bad\"}")
        }
        try await withProxy(backend: backend) { port, _ in
            let answer = await self.send("GET /v1/models HTTP/1.1\r\nHost: localhost\r\nx-api-key: user-key\r\n\r\n", to: port)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 500"), answer)
            XCTAssertTrue(answer.contains("bad"), answer)
            XCTAssertTrue(backend.requests.first.map { String(decoding: $0, as: UTF8.self).lowercased().contains("x-api-key: user-key") } ?? false, "the caller's key is used")
        }
    }

    func testBinaryChunkedAndCompressedBodiesArriveWhole() async throws {
        let backend = LocalSocket.Server(Self.ok())
        try await withProxy(backend: backend) { port, _ in
            let binary = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let auth = "x-api-key: \(Self.key)\r\n"
            _ = await self.send("POST /v1/images/edits HTTP/1.1\r\nHost: localhost\r\n\(auth)Content-Length: \(binary.count)\r\n\r\n", body: binary, to: port)
            XCTAssertTrue(backend.requests.last?.suffix(binary.count) == binary, "binary body")

            _ = await self.send(Self.chat + auth + "Transfer-Encoding: chunked\r\n\r\n3\r\n{\"a\r\n4\r\n\":1}\r\n0\r\n\r\n", to: port)
            let chunked = String(decoding: backend.requests.last ?? Data(), as: UTF8.self)
            XCTAssertTrue(chunked.hasSuffix("\r\n\r\n{\"a\":1}"), chunked)
            XCTAssertTrue(chunked.contains("Content-Length: 7"), chunked)
            XCTAssertFalse(chunked.lowercased().contains("transfer-encoding"), chunked)

            // gzip of {"model":"gpt-6"}
            let compressed = Data(base64Encoded: "H4sIAAAAAAAC/6tWys1PSc1RslJKLyjRNVOqBQCatn8xEQAAAA==") ?? Data()
            let answer = await self.send(Self.chat + auth + "Content-Encoding: gzip\r\nContent-Length: \(compressed.count)\r\n\r\n", body: compressed, to: port)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200"), answer)
            let plain = String(decoding: backend.requests.last ?? Data(), as: UTF8.self)
            XCTAssertTrue(plain.hasSuffix(#"{"model":"gpt-6"}"#), plain)
            XCTAssertFalse(plain.lowercased().contains("content-encoding"), plain)
        }
    }

    func testExpectContinueIsAnsweredBeforeTheBody() async throws {
        try await withProxy(backend: LocalSocket.Server(Self.ok())) { port, _ in
            let (first, rest) = await Task.detached { () -> (String, String) in
                let socket = LocalSocket(port: port)
                defer { socket.close() }
                socket.send(Self.chat + "x-api-key: \(Self.key)\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
                let first = String(decoding: socket.read(), as: UTF8.self)
                socket.send("{}")
                return (first, String(decoding: socket.readAll(), as: UTF8.self))
            }.value
            XCTAssertEqual(first, "HTTP/1.1 100 Continue\r\n\r\n")
            XCTAssertTrue(rest.hasPrefix("HTTP/1.1 200"), rest)
        }
    }

    func testAClientThatLeavesStopsTheBackendRequest() async throws {
        let closed = LocalSocket.Flag()
        let backend = LocalSocket.Server { socket, _ in
            socket.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: 1\n\n")
            if socket.read().isEmpty { closed.set() }
        }
        try await withProxy(backend: backend) { port, _ in
            await Task.detached {
                let socket = LocalSocket(port: port)
                socket.send(Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}")
                _ = socket.read()
                socket.close()
            }.value
            let noticed = await closed.wait(seconds: 3)
            XCTAssertTrue(noticed, "the backend connection was closed")
        }
    }

    func testASilentAnswerSurvivesTheConnectLimitAndEndsAtTheIdleLimit() async throws {
        let backend = LocalSocket.Server { socket, request in
            Thread.sleep(forTimeInterval: String(decoding: request, as: UTF8.self).contains("slow") ? 0.8 : 5)
            socket.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
        }
        try await withProxy(timeouts: .init(request: 5, connect: 0.3, idle: 1.6), backend: backend) { port, _ in
            let slow = await self.send(Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 12\r\n\r\n{\"a\":\"slow\"}", to: port)
            XCTAssertTrue(slow.hasPrefix("HTTP/1.1 200"), slow)
            let silent = await self.send(Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}", to: port)
            XCTAssertTrue(silent.hasPrefix("HTTP/1.1 504"), silent)
        }
    }

    func testAnAnswerThatBreaksOffIsNotPassedOnAsComplete() async throws {
        let backend = LocalSocket.Server { socket, _ in socket.reset() }
        try await withProxy(backend: backend) { port, _ in
            let answer = await self.send(Self.chat + "x-api-key: \(Self.key)\r\nContent-Length: 2\r\n\r\n{}", to: port)
            XCTAssertTrue(answer.hasPrefix("HTTP/1.1 502") || answer.hasPrefix("HTTP/1.1 503"), answer)
        }
    }

    func testWebSocketsAreCarriedBothWays() async throws {
        let backend = LocalSocket.Server { socket, _ in
            socket.send("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
            socket.send(Data("echo:".utf8) + socket.read())
        }
        try await withProxy(backend: backend) { port, _ in
            let (head, echo) = await Task.detached { () -> (String, String) in
                let socket = LocalSocket(port: port)
                defer { socket.close() }
                socket.send("GET /v1/responses HTTP/1.1\r\nHost: localhost\r\nx-api-key: \(Self.key)\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: abc\r\n\r\n")
                let head = String(decoding: socket.read(), as: UTF8.self)
                socket.send("ping")
                return (head, String(decoding: socket.readAll(), as: UTF8.self))
            }.value
            XCTAssertTrue(head.hasPrefix("HTTP/1.1 101"), head)
            XCTAssertEqual(echo, "echo:ping")
            let request = String(decoding: backend.requests.first ?? Data(), as: UTF8.self)
            XCTAssertTrue(request.contains("Upgrade: websocket") && request.contains("Sec-WebSocket-Key: abc"), request)
        }
    }

    func testATakenPortIsReported() async throws {
        let holder = LocalSocket.Server(Self.ok())
        defer { holder.stop() }
        let proxy = ThinkingProxy(proxyPort: holder.port, targetPort: 1, access: CallerAccess(localKey: { "" }, acceptsShared: { false }, userKeys: { [] }))
        let result: Result<Void, ServerStartError> = await withCheckedContinuation { next in proxy.start { next.resume(returning: $0) } }
        XCTAssertEqual(result.failure, .portInUse(Int(holder.port)))
        XCTAssertFalse(proxy.isRunning)
        XCTAssertEqual(PortHolder.find(port: Int(holder.port))?.pid, getpid())
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let error) = self { return error }; return nil }
}

/// A blocking loopback socket, so the tests control every byte.
final class LocalSocket: @unchecked Sendable {
    private let descriptor: Int32
    private var isOpen = true

    private init(descriptor: Int32) {
        self.descriptor = descriptor
        var limit = timeval(tv_sec: 10, tv_usec: 0), on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
    }

    convenience init(port: UInt16) {
        self.init(descriptor: socket(AF_INET, SOCK_STREAM, 0))
        _ = Self.withAddress(port) { connect(descriptor, $0, $1) }
    }

    func send(_ text: String) { send(Data(text.utf8)) }

    func send(_ data: Data) {
        var rest = data[...]
        while !rest.isEmpty {
            let sent = rest.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
            guard sent > 0 else { return }
            rest = rest.dropFirst(sent)
        }
    }

    /// Whatever arrives next; empty at the end.
    func read() -> Data {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count > 0 ? Data(buffer[..<count]) : Data()
    }

    func readAll() -> Data {
        var all = Data()
        while case let next = read(), !next.isEmpty { all.append(next) }
        return all
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        Darwin.close(descriptor)
    }

    /// Closes with an error on the other side.
    func reset() {
        var option = linger(l_onoff: 1, l_linger: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        close()
    }

    private static func withAddress(_ port: UInt16, _ use: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    /// Below the range macOS picks from for outgoing connections, so nothing takes the port in between.
    private static func listen() -> (Int32, UInt16) {
        while true {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0), port = UInt16.random(in: 20_000...45_000)
            if withAddress(port, { bind(descriptor, $0, $1) }) == 0, Darwin.listen(descriptor, 16) == 0 { return (descriptor, port) }
            Darwin.close(descriptor)
        }
    }

    static func freePort() -> UInt16 {
        let (descriptor, port) = listen()
        Darwin.close(descriptor)
        return port
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        private var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func wait(seconds: Double) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !isSet, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
            return isSet
        }
    }

    /// Reads one request with its body, then lets `answer` write what it likes.
    final class Server: @unchecked Sendable {
        let port: UInt16
        private let descriptor: Int32
        private let lock = NSLock()
        private var received: [Data] = []
        var requests: [Data] { lock.lock(); defer { lock.unlock() }; return received }

        init(_ answer: @escaping (LocalSocket, Data) -> Void) {
            (descriptor, port) = LocalSocket.listen()
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(descriptor, nil, nil)
                    guard client >= 0 else { return }
                    Thread.detachNewThread { [self] in
                        let socket = LocalSocket(descriptor: client)
                        defer { socket.close() }
                        guard let request = Self.request(from: socket) else { return }
                        lock.lock(); received.append(request); lock.unlock()
                        answer(socket, request)
                    }
                }
            }
        }

        func stop() { Darwin.close(descriptor) }

        private static func request(from socket: LocalSocket) -> Data? {
            var data = Data()
            while true {
                let next = socket.read()
                if next.isEmpty { return nil }
                data.append(next)
                guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
                let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
                let length = head.components(separatedBy: "content-length: ").dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                if data.count - end.upperBound >= length { return data }
            }
        }
    }
}
