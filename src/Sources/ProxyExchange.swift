import Foundation
import Network

/// One client connection from its first byte to its log line. Everything runs on `queue`, so the
/// state below needs no locks. Whatever happens, `finish` runs once and closes both sockets.
final class ProxyExchange {
    let client: NWConnection
    let queue = DispatchQueue(label: "com.viberouter.proxy-exchange", qos: .userInitiated)
    private(set) var head = ProxyRequestHead(method: "-", target: "-", headers: [])
    private(set) var body = Data()

    private let access: CallerAccess
    private let ampEnabled: () -> Bool
    private let timeouts: ThinkingProxy.Timeouts
    private let route: (ProxyExchange, ProxyRoute) -> Void
    private let onFinish: (ProxyExchange) -> Void

    private let id = String(UUID().uuidString.prefix(8)).lowercased()
    private let startedAt = Date()
    private var model: String?
    /// The local page that is asking, when a browser sent the request.
    private(set) var callerOrigin: String?
    private var status: Int?
    /// Nil when someone else writes the answer.
    private var sentBytes: Int? = 0
    private var upstream: NWConnection?
    private var isTunnel = false
    private var finished = false
    /// The answer is on its way out, so the connection closing is the normal end.
    private var answered = false
    private var isWatchingClient = false
    private var cancellations: [() -> Void] = []
    private lazy var timer = DispatchSource.makeTimerSource(queue: queue)
    private var onTimeout: () -> Void = {}

    static let bodyLimit = 64 * 1024 * 1024
    private static let headLimit = 64 * 1024

    init(client: NWConnection, access: CallerAccess, ampEnabled: @escaping () -> Bool, timeouts: ThinkingProxy.Timeouts,
         route: @escaping (ProxyExchange, ProxyRoute) -> Void, onFinish: @escaping (ProxyExchange) -> Void) {
        self.client = client
        self.access = access
        self.ampEnabled = ampEnabled
        self.timeouts = timeouts
        self.route = route
        self.onFinish = onFinish
    }

    var errorFormat: ProxyErrorFormat { ProxyErrorFormat(path: head.path) }

    // MARK: - Life cycle

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish("client_closed")
            default: break
            }
        }
        timer.setEventHandler { [weak self] in self?.onTimeout() }
        timer.activate()
        arm(timeouts.request) { [weak self] in self?.finish("client_silent") }
        client.start(queue: queue)
        receiveHead(Data())
    }

    func stop() {
        queue.async { self.finish("proxy_stopped") }
    }

    /// Runs when the exchange ends early or normally, such as to stop a generation nobody waits for.
    func onEnd(_ action: @escaping () -> Void) {
        queue.async {
            if self.finished { action() } else { self.cancellations.append(action) }
        }
    }

    func note(model: String?, status: Int? = nil) {
        queue.async {
            if let model { self.model = String(model.prefix(100)).components(separatedBy: .newlines).joined() }
            if let status {
                self.status = status
                self.sentBytes = nil
            }
        }
    }

    /// Call before handing the last bytes to someone who closes the connection themselves.
    func willClose() {
        queue.async { self.answered = true }
    }

    private func arm(_ seconds: TimeInterval, _ action: @escaping () -> Void) {
        onTimeout = action
        timer.schedule(deadline: .now() + seconds)
    }

    private func finish(_ outcome: String) {
        guard !finished else { return }
        finished = true
        let outcome = answered ? "ok" : outcome
        timer.cancel()
        onTimeout = {}
        for connection in [upstream, client].compactMap({ $0 }) {
            connection.stateUpdateHandler = nil
            // An aborted answer must not look like a complete one to the client.
            if outcome == "ok" { connection.cancel() } else { connection.forceCancel() }
        }
        cancellations.forEach { $0() }
        cancellations = []
        if head.method != "-" {
            NSLog("[Proxy] id=%@ %@ %@ model=%@ status=%@ bytes=%@ duration=%.2fs outcome=%@",
                  id, head.method, head.path, model ?? "-", status.map(String.init) ?? "-", sentBytes.map(String.init) ?? "-", Date().timeIntervalSince(startedAt), outcome)
        }
        onFinish(self)
    }

    // MARK: - Request

    private func receiveHead(_ buffer: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, complete, error in
            guard !finished else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: ProxyRequestHead.terminator) {
                guard let head = ProxyRequestHead(buffer[..<end.lowerBound]) else { return fail(400, "This is not a valid HTTP request.") }
                accept(head, leftover: Data(buffer[end.upperBound...]))
            } else if buffer.count > Self.headLimit {
                fail(431, "The request headers are too large.")
            } else if complete || error != nil {
                finish("client_closed")
            } else {
                receiveHead(buffer)
            }
        }
    }

    private func accept(_ head: ProxyRequestHead, leftover: Data) {
        self.head = head
        if let refusal = LocalRequestGuard.refusal(headers: head.headers) { return fail(403, refusal) }
        // Only local pages get this far, and theirs must be able to read an error too.
        callerOrigin = head.value("Origin")
        if head.method == "OPTIONS", callerOrigin != nil, head.value("Access-Control-Request-Method") != nil {
            // A browser cannot send a key with its preflight.
            return respond(status: 200, headers: [
                ("Access-Control-Allow-Methods", "GET, POST, OPTIONS"),
                ("Access-Control-Allow-Headers", head.value("Access-Control-Request-Headers") ?? "Authorization, Content-Type"),
            ], body: Data())
        }

        let destination = ProxyRoute.route(head.target, ampEnabled: ampEnabled())
        switch destination {
        case .console:
            return redirect(to: ManagementCredentials.managementHTMLURL.absoluteString)
        case .management, .unknown:
            let base = "http://localhost:\(ProxyPorts.client)"
            return fail(404, "VibeRouter has no \(head.path) endpoint. Use a base URL of \(base) or \(base)/v1.")
        case .amp(let target) where !target.hasPrefix("/api/"):
            // Amp's web pages, opened in a browser. Its sign-in has to finish on ampcode.com to keep its cookies.
            return redirect(to: "https://ampcode.com" + target)
        case .amp(let target) where target.hasPrefix("/api/auth/cli-login"):
            return redirect(to: "https://ampcode.com" + target.dropFirst(4))
        case .backend, .amp:
            break
        }
        // What goes to ampcode.com uses no account of VibeRouter's, and Amp signs it with its own key.
        // The health check only says that the server is there, and the console asks it without a key.
        if case .backend = destination, head.path != "/healthz", !access.allows(head.headers) { return fail(401, CallerAccess.refusal) }

        if head.isWebSocketUpgrade {
            body = leftover
            return process(destination)
        }
        switch head.bodyLength {
        case .none:
            process(destination)
        case .invalid:
            fail(400, "The request body length is not valid.")
        case .length(let length) where length > Self.bodyLimit:
            fail(413, "The request is larger than 64 MB.")
        case .length(let length):
            invite(length > leftover.count)
            receiveBody(leftover, length: length, destination)
        case .chunked:
            invite(true)
            receiveChunks(leftover, ChunkedBodyDecoder(limit: Self.bodyLimit), destination)
        }
    }

    /// Answers `Expect: 100-continue`, or the client waits a second or more before it sends the body.
    private func invite(_ bodyIsMissing: Bool) {
        guard bodyIsMissing, head.lists("100-continue", in: "Expect") else { return }
        client.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
    }

    private func receiveMore(_ handle: @escaping (Data) -> Void) {
        arm(timeouts.request) { [weak self] in self?.fail(408, "The request stopped before it was complete.") }
        client.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [self] data, _, _, _ in
            guard !finished else { return }
            guard let data, !data.isEmpty else { return finish("client_closed") }
            handle(data)
        }
    }

    private func receiveBody(_ received: Data, length: Int, _ destination: ProxyRoute) {
        // Kept in the property rather than passed along, so appending never copies what is there.
        body.append(received)
        if body.count >= length {
            body = body.count == length ? body : Data(body.prefix(length))
            return process(destination)
        }
        receiveMore { [self] in receiveBody($0, length: length, destination) }
    }

    private func receiveChunks(_ received: Data, _ decoder: ChunkedBodyDecoder, _ destination: ProxyRoute) {
        var decoder = decoder
        do { try decoder.append(received) }
        catch ChunkedBodyDecoder.Failure.tooLarge { return fail(413, "The request is larger than 64 MB.") }
        catch { return fail(400, "The chunked request body is not valid.") }
        if decoder.isComplete {
            body = decoder.body
            return process(destination)
        }
        receiveMore { [self, decoder] in receiveChunks($0, decoder, destination) }
    }

    private func process(_ destination: ProxyRoute) {
        if !body.isEmpty, let encoding = head.value("Content-Encoding")?.lowercased(), ["gzip", "x-gzip"].contains(encoding) {
            do { body = try GzipBody.decoded(body, limit: Self.bodyLimit) }
            catch GzipBody.Failure.tooLarge { return fail(413, "The request is larger than 64 MB.") }
            catch { return fail(400, "The compressed request body is not valid.") }
            head.headers.removeAll { $0.0.lowercased() == "content-encoding" }
        }
        // From here only the answer can take long, and each route sets its own limit for that.
        timer.schedule(deadline: .distantFuture)
        isWatchingClient = true
        watchClient()
        route(self, destination)
    }

    /// Notices a client that gives up, so the provider stops generating and the plan is not used up.
    private func watchClient() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, complete, error in
            guard !finished else { return }
            if let data, !data.isEmpty, isTunnel {
                upstream?.send(content: data, completion: .contentProcessed { [self] error in
                    if error != nil || complete { finish("ok") } else { watchClient() }
                })
            } else if complete || error != nil {
                finish(isTunnel ? "ok" : "client_closed")
            } else {
                watchClient()
            }
        }
    }

    // MARK: - Response

    func fail(_ status: Int, _ message: String) {
        respond(status: status, body: errorFormat.body(status: status, message: message))
    }

    func redirect(to location: String) {
        respond(status: 302, headers: [("Location", location)], body: Data())
    }

    func respond(json object: [String: Any], status: Int = 200) {
        respond(status: status, body: (try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)) ?? Data("{}".utf8))
    }

    func respond(status: Int, contentType: String = "application/json", headers: [(String, String)] = [], body: Data) {
        queue.async { [self] in
            guard !finished, !answered else { return }
            // Part of an answer is already out, so an error can only be shown by breaking it off.
            guard self.status == nil else { return finish("upstream_closed") }
            answered = true
            upstream?.stateUpdateHandler = nil
            upstream?.forceCancel()
            self.status = status
            sentBytes = body.count
            let isHead = head.method == "HEAD"
            let cors = callerOrigin.map { [("Access-Control-Allow-Origin", $0), ("Vary", "Origin")] } ?? []
            var data = ProxyResponse.data(status: status, contentType: contentType, headers: headers + cors, body: body)
            if isHead { data = data.prefix(data.count - body.count) }
            client.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] error in
                guard !finished else { return }
                guard error == nil else { return finish("client_closed") }
                guard !isWatchingClient else { return finish("ok") }
                // Closing while the client still sends its body would reset the connection and lose the answer.
                arm(2) { [weak self] in self?.finish("ok") }
                drain()
            })
        }
    }

    private func drain() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [self] _, _, complete, error in
            guard !finished else { return }
            if complete || error != nil { finish("ok") } else { drain() }
        }
    }

    /// Sends `request` to a server and passes the answer back as it arrives. `instead` runs when the
    /// server cannot be reached, or `rewriteHead` returns nil, and may relay the request to another one.
    func relay(_ request: ProxyRequestHead, body: Data, to endpoint: NWEndpoint, tls: Bool, unreachable: String,
               connectWithin: TimeInterval? = nil, rewriteHead: ((String) -> String?)? = nil, instead: (() -> Void)? = nil) {
        queue.async { [self] in
            guard !finished else { return }
            let giveUp = { [weak self] in
                guard let self, let instead else { self?.fail(503, unreachable); return }
                self.upstream?.stateUpdateHandler = nil
                self.upstream?.forceCancel()
                self.upstream = nil
                self.timer.schedule(deadline: .distantFuture)
                instead()
            }
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            // Finds a server that vanished without closing, however long a model thinks in silence.
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 60
            tcp.keepaliveInterval = 15
            tcp.keepaliveCount = 4
            let connection = NWConnection(to: endpoint, using: NWParameters(tls: tls ? .init() : nil, tcp: tcp))
            upstream = connection
            arm(connectWithin ?? timeouts.connect, giveUp)
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.finished, !self.answered else { return }
                switch state {
                case .ready:
                    self.arm(self.timeouts.idle) { [weak self] in self?.fail(504, "The provider did not answer in time. Try again.") }
                    connection.send(content: request.serialized(body: body), completion: .contentProcessed { _ in })
                    // An early answer, such as a refusal, can come before the whole body is sent.
                    self.receiveAnswer(from: connection, isUpgrade: request.isWebSocketUpgrade, rewriteHead: rewriteHead, giveUp: giveUp)
                case .waiting:
                    // Network waits here for the server to appear. On this Mac it means nothing listens on the port.
                    if !tls || instead != nil { giveUp() }
                case .failed:
                    giveUp()
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func receiveAnswer(from connection: NWConnection, isUpgrade: Bool, rewriteHead: ((String) -> String?)?, giveUp: @escaping () -> Void = {},
                               held: Data = Data()) {
        connection.receive(minimumIncompleteLength: status == nil ? 12 : 1, maximumLength: 65_536) { [self] data, _, complete, error in
            guard !finished, !answered, upstream === connection else { return }
            var chunk = held
            if let data { chunk.append(data) }
            guard !chunk.isEmpty else {
                if status == nil { return fail(502, "The provider closed the connection without an answer. Try again.") }
                return finish(error == nil ? "ok" : "upstream_closed")
            }
            ProxyActivity.mark()
            if let rewriteHead, status == nil {
                if let end = chunk.range(of: ProxyRequestHead.terminator) {
                    guard let text = rewriteHead(String(data: chunk[..<end.upperBound], encoding: .isoLatin1) ?? "") else { return giveUp() }
                    chunk = (text.data(using: .isoLatin1) ?? Data()) + chunk[end.upperBound...]
                } else if !complete, error == nil, chunk.count < Self.headLimit {
                    return receiveAnswer(from: connection, isUpgrade: isUpgrade, rewriteHead: rewriteHead, giveUp: giveUp, held: chunk)
                }
            }
            if status == nil {
                status = ProxyResponse.status(in: chunk) ?? 502
                isTunnel = isUpgrade && status == 101
            }
            sentBytes = (sentBytes ?? 0) + chunk.count
            if isTunnel {
                // A quiet socket is normal here, and TCP keep-alive finds a dead one.
                timer.schedule(deadline: .distantFuture)
            } else {
                arm(timeouts.idle) { [weak self] in self?.finish("upstream_silent") }
            }
            // Reads the next piece only after this one is out, so a slow client slows the provider down too.
            client.send(content: chunk, completion: .contentProcessed { [self] sendError in
                guard !finished else { return }
                if sendError != nil { return finish("client_closed") }
                if error != nil { return finish("upstream_closed") }
                guard complete else { return receiveAnswer(from: connection, isUpgrade: isUpgrade, rewriteHead: nil) }
                client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in finish("ok") })
            })
        }
    }
}
