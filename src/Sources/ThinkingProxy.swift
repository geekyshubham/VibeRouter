import Foundation
import Network

struct VercelGatewayConfig {
    var enabled: Bool
    var apiKey: String

    var isActive: Bool { enabled && !apiKey.isEmpty }
}

/// The server on the client port. It checks the caller, serves Kiro itself, and passes everything
/// else to the backend, Vercel or Amp. `ProxyExchange` handles one connection.
final class ThinkingProxy {
    struct Timeouts {
        /// Longest wait for the next piece of a request.
        var request: TimeInterval = 60
        var connect: TimeInterval = 10
        /// Longest silence in an answer. Generous, because a model can think for many minutes without a word.
        var idle: TimeInterval = 30 * 60
    }

    /// Read again on every start, because the user can change it.
    private(set) var proxyPort: UInt16
    private let fixedPort: UInt16?
    private let targetPort: UInt16
    private let access: CallerAccess
    private let ampEnabled: (() -> Bool)?
    private let timeouts: Timeouts
    private(set) var isRunning = false
    /// The server that answers instead of this Mac, while it can be reached.
    var remote: () -> ServerConnection? = { RemoteServer.shared.route }
    var remoteFailed: () -> Void = { RemoteServer.shared.requestFailed() }
    /// The listener died after it had started, for example because the network stack was reset.
    var onUnexpectedStop: (() -> Void)?

    private let stateQueue = DispatchQueue(label: "com.viberouter.thinking-proxy-state")
    private var listener: NWListener?
    private var exchanges: [ObjectIdentifier: ProxyExchange] = [:]
    private var currentVercelConfig = VercelGatewayConfig(enabled: false, apiKey: "")

    var vercelConfig: VercelGatewayConfig {
        get { stateQueue.sync { currentVercelConfig } }
        set { stateQueue.sync { currentVercelConfig = newValue } }
    }

    init(proxyPort: UInt16? = nil, targetPort: UInt16 = UInt16(ProxyPorts.backend),
         access: CallerAccess = CallerAccess(), ampEnabled: (() -> Bool)? = nil, timeouts: Timeouts = Timeouts()) {
        fixedPort = proxyPort
        self.proxyPort = proxyPort ?? UInt16(ProxyPorts.client)
        self.targetPort = targetPort
        self.access = access
        self.ampEnabled = ampEnabled
        self.timeouts = timeouts
    }

    // MARK: - Listening

    /// Reports once, on the main queue, whether the port could be opened.
    func start(completion: @escaping (Result<Void, ServerStartError>) -> Void = { _ in }) {
        let report = { (result: Result<Void, ServerStartError>) in
            DispatchQueue.main.async { completion(result) }
        }
        let number = fixedPort ?? UInt16(ProxyPorts.client)
        guard let port = NWEndpoint.Port(rawValue: number) else { return report(.failure(.failed("Port \(number) is not valid."))) }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Loopback only. Listening on every interface let other devices on the network in.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener: NWListener
        do { listener = try NWListener(using: parameters) }
        catch { return report(.failure(.failed("VibeRouter could not open port \(number): \(error.localizedDescription)"))) }

        let isFirst = stateQueue.sync { () -> Bool in
            guard self.listener == nil else { return false }
            self.listener = listener
            proxyPort = number
            return true
        }
        guard isFirst else { return report(.success(())) }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .ready:
                NSLog("[ThinkingProxy] Listening on port %d", Int(self.proxyPort))
                DispatchQueue.main.async {
                    guard self.stateQueue.sync(execute: { self.listener === listener }) else { return }
                    self.isRunning = true
                    completion(.success(()))
                }
            case .waiting(let error), .failed(let error):
                NSLog("[ThinkingProxy] Could not listen on port %d: %@", Int(self.proxyPort), "\(error)")
                // Drop it, or the next start would find it here and leave the port closed.
                let wasCurrent = self.stateQueue.sync { () -> Bool in
                    guard self.listener === listener else { return false }
                    self.listener = nil
                    return true
                }
                listener.stateUpdateHandler = nil
                listener.cancel()
                guard wasCurrent else { return }
                DispatchQueue.main.async {
                    if self.isRunning {
                        self.isRunning = false
                        self.onUnexpectedStop?()
                    } else {
                        completion(.failure(error == .posix(.EADDRINUSE)
                            ? .portInUse(Int(number)) : .failed("VibeRouter could not open port \(number): \(error.localizedDescription)")))
                    }
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.handle($0) }
        listener.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        let (listener, open) = stateQueue.sync { () -> (NWListener?, [ProxyExchange]) in
            defer { self.listener = nil }
            return (self.listener, Array(exchanges.values))
        }
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        open.forEach { $0.stop() }
        let update = { self.isRunning = false }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
        if listener != nil { NSLog("[ThinkingProxy] Stopped") }
    }

    private func handle(_ connection: NWConnection) {
        let exchange = ProxyExchange(
            client: connection, access: access,
            ampEnabled: ampEnabled ?? { [proxyPort] in ProxyRoute.ampPointsHere(port: proxyPort) },
            timeouts: timeouts,
            route: { [weak self] exchange, route in self?.dispatch(exchange, route) },
            onFinish: { [weak self] exchange in
                self?.stateQueue.async { self?.exchanges[ObjectIdentifier(exchange)] = nil }
            }
        )
        stateQueue.sync { exchanges[ObjectIdentifier(exchange)] = exchange }
        exchange.start()
    }

    // MARK: - Routing

    private func dispatch(_ exchange: ProxyExchange, _ route: ProxyRoute) {
        let head = exchange.head
        switch route {
        case .amp(let target):
            relayToAmp(exchange, target: target)
        case .backend(let path):
            if head.method == "POST", !exchange.body.isEmpty { ProxyActivity.mark() }
            if let server = remote(), head.path != "/healthz" {
                relayToServer(server, exchange, path)
            } else {
                serveHere(exchange, path)
            }
        case .console, .management, .unknown:
            // Answered before the body was read.
            break
        }
    }

    /// Answers with the accounts on this Mac.
    private func serveHere(_ exchange: ProxyExchange, _ rewrittenPath: String) {
        let head = exchange.head
        guard head.method == "POST", !exchange.body.isEmpty else {
            // The list is tagged with each model's provider, which the backend leaves out.
            if head.method == "GET", rewrittenPath.prefix(while: { $0 != "?" }).hasSuffix("/v1/models") {
                serveMergedModelCatalog(exchange)
            } else {
                relayToBackend(exchange, target: rewrittenPath, body: exchange.body)
            }
            return
        }
        let request = ProxyRequestRewriter.rewrite(exchange.body, path: rewrittenPath, headers: head.headers)
        exchange.note(model: request.model)
        let kiroRoute = KiroDirectProvider.httpRoute(for: rewrittenPath)

        // The backend has no Kiro executor and would answer "unknown provider".
        if let kiroRoute, let model = request.model, KiroDirectProvider.isKiroModel(model) {
            let text = String(decoding: request.body, as: UTF8.self)
            switch kiroRoute {
            case .countTokens:
                exchange.respond(json: ["input_tokens": KiroDirectProvider.translateRequest(anthropicBody: text)?.estimatedInputTokens ?? 1])
            case .messages:
                guard let translated = KiroDirectProvider.translateRequest(anthropicBody: text) else {
                    return exchange.fail(400, "Could not read this Kiro request.")
                }
                serveKiro(translated, exchange)
            }
            return
        }
        let vercel = vercelConfig
        // Vercel is called with the Anthropic format only.
        if vercel.isActive, kiroRoute == .messages, let model = request.model,
           ProxyRequestRewriter.isClaude(model), !request.usesCopilotAlias {
            relayToVercel(exchange, request, apiKey: vercel.apiKey)
            return
        }
        relayToBackend(exchange, target: rewrittenPath, body: request.body, wantsThinkingHeader: request.wantsThinkingHeader)
    }

    // MARK: - The server

    /// Time to reach the server before this Mac answers itself. A tool waits for it, so it is short.
    private static let serverConnectTime: TimeInterval = 4

    private func relayToServer(_ server: ServerConnection, _ exchange: ProxyExchange, _ path: String) {
        let here = { [weak self] in
            guard let self else { return }
            self.remoteFailed()
            self.serveHere(exchange, path)
        }
        var head = exchange.head, body = exchange.body, wantsThinkingHeader = false
        if head.method == "GET", path.prefix(while: { $0 != "?" }).hasSuffix("/v1/models") {
            return serveModels(exchange, from: server.address.appendingPathComponent("v1/models"),
                               keys: [("Authorization", "Bearer \(server.accessKey)")], timeout: Self.serverConnectTime * 2, instead: here)
        }
        if head.method == "POST", !body.isEmpty {
            let request = ProxyRequestRewriter.rewrite(body, path: path, headers: head.headers)
            // Copilot has no place on the server.
            if request.usesCopilotAlias { return serveHere(exchange, path) }
            exchange.note(model: request.model)
            (body, wantsThinkingHeader) = (request.body, request.wantsThinkingHeader)
        }
        // This Mac's keys mean nothing there, and the server refuses requests that a web page sent.
        head.headers = Self.forwarded(head, without: ["authorization", "x-api-key", "x-goog-api-key", "origin", "referer", "cookie",
                                                      "sec-fetch-site", "sec-fetch-mode", "sec-fetch-dest"],
                                      bodyCount: body.count, host: server.hostHeader, wantsThinkingHeader: wantsThinkingHeader)
            + [("Authorization", "Bearer \(server.accessKey)")]
        head.target = path
        guard let port = NWEndpoint.Port(rawValue: server.port) else { return here() }
        let fromPage = exchange.callerOrigin != nil
        exchange.relay(head, body: body, to: .hostPort(host: .init(server.host), port: port), tls: server.usesTLS,
                       unreachable: Self.backendDown, connectWithin: Self.serverConnectTime,
                       rewriteHead: { [weak self] answer in
                           if ProxyResponse.status(in: Data(answer.utf8)) == 502 {
                               // Tailscale answers with an empty one while VibeRouter is not running there.
                               // VibeRouter's own always says what is wrong.
                               if answer.lowercased().contains("\r\ncontent-length: 0\r\n") { return nil }
                               self?.remoteFailed()
                           }
                           return fromPage ? Self.readableByLocalPages(answer) : answer
                       }, instead: here)
    }

    private static let interleavedThinking = "interleaved-thinking-2025-05-14"

    /// The caller's headers without those that describe this connection only.
    private static func forwarded(_ head: ProxyRequestHead, without extra: Set<String> = [], bodyCount: Int, host: String, wantsThinkingHeader: Bool = false) -> [(String, String)] {
        let upgrades = head.isWebSocketUpgrade
        var dropped: Set<String> = ["host", "content-length", "transfer-encoding", "expect", "connection", "keep-alive", "proxy-connection", "upgrade"]
        dropped.formUnion(extra)
        for value in head.values("Connection") {
            dropped.formUnion(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        }
        var headers = head.headers.filter { !dropped.contains($0.0.lowercased()) }
        if wantsThinkingHeader {
            if let index = headers.firstIndex(where: { $0.0.lowercased() == "anthropic-beta" }) {
                if !headers[index].1.contains(interleavedThinking) { headers[index].1 += ",\(interleavedThinking)" }
            } else {
                headers.append(("anthropic-beta", interleavedThinking))
            }
        }
        headers.append(("Host", host))
        if upgrades {
            headers += [("Connection", "Upgrade"), ("Upgrade", "websocket")]
        } else {
            // One request per connection, so the end of the answer is the end of the connection.
            headers += [("Connection", "close"), ("Content-Length", String(bodyCount))]
        }
        return headers
    }

    static let backendDown = "VibeRouter's server is not running. It restarts by itself; if this stays, open VibeRouter and press Start."

    private func relayToBackend(_ exchange: ProxyExchange, target: String, body: Data, wantsThinkingHeader: Bool = false) {
        var head = exchange.head
        head.headers = Self.forwarded(head, bodyCount: body.count, host: "127.0.0.1:\(targetPort)", wantsThinkingHeader: wantsThinkingHeader)
        head.target = target
        guard let port = NWEndpoint.Port(rawValue: targetPort) else { return exchange.fail(503, Self.backendDown) }
        exchange.relay(head, body: body, to: .hostPort(host: "127.0.0.1", port: port), tls: false, unreachable: Self.backendDown)
    }

    private func relayToVercel(_ exchange: ProxyExchange, _ request: ProxyRequestRewriter.Result, apiKey: String) {
        let host = "ai-gateway.vercel.sh"
        var head = exchange.head
        // None of the caller's keys may reach Vercel.
        head.headers = Self.forwarded(
            head, without: ["authorization", "x-api-key", "x-goog-api-key", "anthropic-version", "content-type"],
            bodyCount: request.body.count, host: host, wantsThinkingHeader: request.wantsThinkingHeader
        ) + [("x-api-key", apiKey), ("anthropic-version", "2023-06-01"), ("content-type", "application/json")]
        head.target = "/v1/messages"
        exchange.relay(head, body: request.body, to: .hostPort(host: .init(host), port: 443), tls: true,
                       unreachable: "Could not reach Vercel. Check your internet connection and try again.", rewriteHead: Self.readableByLocalPages)
    }

    /// Lets the console read the answer. Pages from anywhere else were refused before this.
    static func readableByLocalPages(_ head: String) -> String {
        guard head.range(of: "\r\nAccess-Control-Allow-Origin:", options: .caseInsensitive) == nil,
              let end = head.range(of: "\r\n\r\n", options: .backwards) else { return head }
        return head.replacingCharacters(in: end, with: "\r\nAccess-Control-Allow-Origin: *\r\n\r\n")
    }

    // MARK: - Amp

    private func relayToAmp(_ exchange: ProxyExchange, target: String) {
        var head = exchange.head
        let ownKeys = CallerAccess.presentedKeys(head.headers).filter(access.isOwnKey)
        head.headers = Self.forwarded(head, bodyCount: exchange.body.count, host: "ampcode.com")
            .filter { header in !ownKeys.contains { header.1.contains($0) } }
        head.target = target
        exchange.relay(head, body: exchange.body, to: .hostPort(host: "ampcode.com", port: 443), tls: true,
                       unreachable: "Could not reach ampcode.com. Check your internet connection and try again.",
                       rewriteHead: Self.localizedAmpHead)
    }

    /// Keeps Amp's redirects and cookies on this address.
    static func localizedAmpHead(_ head: String) -> String {
        head.components(separatedBy: "\r\n").map { line in
            let name = line.prefix { $0 != ":" }.lowercased()
            if name == "location" {
                let target = line.dropFirst(9).trimmingCharacters(in: .whitespaces)
                for site in ["https://ampcode.com/", "http://ampcode.com/", "/"] where target.lowercased().hasPrefix(site) {
                    return "Location: /api/" + target.dropFirst(site.count)
                }
            }
            if name == "set-cookie" {
                return line.replacingOccurrences(of: #"Domain=\.?ampcode\.com"#, with: "Domain=localhost", options: [.regularExpression, .caseInsensitive])
            }
            return line
        }.joined(separator: "\r\n")
    }

    // MARK: - Kiro

    static func preservesClaudeProtocol(body: String, headers: [(String, String)]) -> Bool {
        headers.contains { name, value in
            name.lowercased() == "user-agent" && (value.hasPrefix("claude-cli/") || value.hasPrefix("claude-code/"))
        } || JSONEdit(Data(body.utf8))?.raw("safeguards") != nil
    }

    private func serveKiro(_ translated: KiroDirectProvider.TranslatedRequest, _ exchange: ProxyExchange) {
        if let error = translated.validationError {
            return exchange.fail(400, error)
        }
        let connection = exchange.client
        let stream = translated.stream ? KiroClientStream(connection: connection) : nil
        if stream != nil { exchange.note(model: nil, status: 200) }
        let messageID = KiroDirectProvider.newMessageID()
        let task = Task {
            do { try await stream?.start(model: translated.model, messageID: messageID, inputTokens: translated.estimatedInputTokens) }
            catch { connection.cancel(); return }
            let heartbeat = Task {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: 10_000_000_000)
                        ProxyActivity.mark()
                        try await stream?.ping()
                    } catch { break }
                }
            }
            defer { heartbeat.cancel() }
            switch await KiroDirectProvider.send(
                conversationState: translated.conversationState,
                systemPrompt: translated.systemPrompt,
                onFrame: { frame in try await stream?.consume(frame) }
            ) {
            case .failure(let status, let message):
                NSLog("[ThinkingProxy] Kiro request failed (%d): %@", status, message)
                if let stream {
                    exchange.willClose()
                    await stream.fail(status: status, message: message)
                } else {
                    exchange.fail(status, message)
                }
            case .success(let reply, let delivery):
                let usage = KiroDirectProvider.usageFigures(
                    reply: reply,
                    payloadBytes: delivery.payloadBytes,
                    contextWindowTokens: reply.contextUsagePercentage == nil
                        ? nil
                        : KiroDirectProvider.contextWindowTokens(forUpstreamID: translated.upstreamModel)
                )
                NSLog(
                    "[ThinkingProxy] Kiro replied (%.4f credits, %d tool calls, %@, %d in / %d out via %@)",
                    reply.credits, reply.toolCalls.count, delivery.credential.ledgerAccount,
                    usage.inputTokens, usage.outputTokens, usage.source.rawValue
                )
                // Kiro's smaller upstream window must not mask Claude's growing
                // local conversation; otherwise auto-compaction never runs.
                let clientUsage = KiroDirectProvider.UsageFigures(
                    inputTokens: max(usage.inputTokens, translated.estimatedInputTokens - usage.cacheReadTokens - usage.cacheWriteTokens),
                    outputTokens: usage.outputTokens, cacheReadTokens: usage.cacheReadTokens,
                    cacheWriteTokens: usage.cacheWriteTokens, source: usage.source
                )
                if let stream {
                    exchange.willClose()
                    do { try await stream.finish(reply: reply, usage: clientUsage) }
                    catch { connection.cancel() }
                } else {
                    let payload = KiroDirectProvider.anthropicMessageJSON(
                        reply: reply,
                        model: translated.model,
                        usage: clientUsage,
                        messageID: messageID
                    )
                    exchange.respond(json: payload)
                }
                KiroProxyUsageLedger.append(KiroDirectProvider.ledgerEntry(
                    reply: reply,
                    delivery: delivery,
                    usage: usage,
                    upstreamModel: translated.upstreamModel,
                    claudeMessageID: messageID
                ))
            }
        }
        exchange.onEnd { task.cancel() }
    }

    // MARK: - Model list

    private func serveMergedModelCatalog(_ exchange: ProxyExchange) {
        let keys = exchange.head.headers.filter { ["authorization", "x-api-key", "x-goog-api-key"].contains($0.0.lowercased()) }
        serveModels(exchange, from: URL(string: "http://127.0.0.1:\(targetPort)/v1/models")!, keys: keys, timeout: 15)
    }

    private func serveModels(_ exchange: ProxyExchange, from url: URL, keys: [(String, String)], timeout: TimeInterval, instead: (() -> Void)? = nil) {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        for (name, value) in keys { request.setValue(value, forHTTPHeaderField: name) }
        let task = Task { [request] in
            let answer = try? await AppHTTP.session.data(for: request)
            guard !Task.isCancelled else { return }
            if let instead, (answer?.1 as? HTTPURLResponse)?.statusCode != 200 { return instead() }
            guard let (data, response) = answer, let status = (response as? HTTPURLResponse)?.statusCode else {
                return exchange.fail(503, Self.backendDown)
            }
            guard status == 200, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = root["data"] as? [[String: Any]] else {
                // The real error. An empty list with status 200 looked healthy when nothing worked.
                return status == 200
                    ? exchange.fail(502, "VibeRouter's server sent a model list that could not be read. Restart VibeRouter.")
                    : exchange.respond(status: status, body: data)
            }
            let models = list.map(ModelProviderLabel.tag)
            // The backend registers the Kiro bridge too. Re-adding its raw
            // catalog here would resurrect disabled models and providers.
            var payload: [String: Any] = ["object": "list", "data": models, "has_more": false]
            if let first = models.first?["id"] as? String { payload["first_id"] = first }
            if let last = models.last?["id"] as? String { payload["last_id"] = last }
            exchange.respond(json: payload)
        }
        exchange.onEnd { task.cancel() }
    }
}

/// When the proxy last carried model traffic. T3 Code closes a provider's running sessions when that
/// provider's settings change, so VibeRouter only rewrites them after a quiet spell.
enum ProxyActivity {
    private static let lock = NSLock()
    private static var last = Date.distantPast

    static func mark(_ now: Date = Date()) {
        lock.lock(); last = now; lock.unlock()
    }

    static func isQuiet(for seconds: TimeInterval, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return now.timeIntervalSince(last) >= seconds
    }
}
