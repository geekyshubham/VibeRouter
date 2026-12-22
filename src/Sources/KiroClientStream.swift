import Foundation
import Network

/// Serializes SSE writes with transport backpressure. Pings keep long Kiro
/// reasoning turns alive even when there are no visible text deltas yet.
actor KiroClientStream {
    private let connection: NWConnection
    /// How long a reply without text may keep the response unopened. Clients give up on
    /// a silent connection, so after this the pings matter more than a real error status.
    private let holdLimit: TimeInterval
    private var opening: (message: [String: Any], since: Date)?
    private var textStarted = false
    private var closed = false

    init(connection: NWConnection, holdLimit: TimeInterval = 25) {
        self.connection = connection
        self.holdLimit = holdLimit
    }

    /// Nothing is sent yet: once the client has seen "200 OK", a Kiro failure can no longer
    /// be an HTTP error, and the backend then treats the attempt as a success and does not fail over.
    func start(model: String, messageID: String, inputTokens: Int) async throws {
        opening = ([
            "id": messageID, "type": "message", "role": "assistant", "model": model,
            "content": [], "stop_reason": NSNull(), "stop_sequence": NSNull(),
            "usage": ["input_tokens": inputTokens, "output_tokens": 0,
                      "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0],
        ], Date())
    }

    /// One write, so an event sent meanwhile cannot land between the headers and message_start.
    private func open() async throws {
        guard let message = opening?.message else { return }
        opening = nil
        try await write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Accel-Buffering: no\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
            + (try eventText("message_start", ["message": message])))
    }

    func ping() async throws {
        guard !closed else { return }
        if let opening, Date().timeIntervalSince(opening.since) < holdLimit { return }
        try await open()
        try await event("ping", [:])
    }

    func consume(_ frame: KiroDirectProvider.Frame) async throws {
        guard !closed, frame.eventType == "assistantResponseEvent",
              let text = frame.payload["content"] as? String, !text.isEmpty else { return }
        try await open()
        if !textStarted {
            textStarted = true
            try await event("content_block_start", ["index": 0, "content_block": ["type": "text", "text": ""]])
        }
        try await event("content_block_delta", ["index": 0, "delta": ["type": "text_delta", "text": text]])
    }

    func finish(reply: KiroDirectProvider.AssembledReply, usage: KiroDirectProvider.UsageFigures) async throws {
        guard !closed else { return }
        closed = true
        try await open()
        var index = 0
        if textStarted {
            try await event("content_block_stop", ["index": 0])
            index = 1
        }
        for call in reply.toolCalls {
            try await event("content_block_start", ["index": index, "content_block": [
                "type": "tool_use", "id": call.id, "name": call.name, "input": [String: Any](),
            ]])
            try await event("content_block_delta", ["index": index, "delta": ["type": "input_json_delta", "partial_json": call.argumentsJSON]])
            try await event("content_block_stop", ["index": index])
            index += 1
        }
        try await event("message_delta", [
            "delta": ["stop_reason": reply.stopReason, "stop_sequence": reply.stopSequence as Any? ?? NSNull()],
            "usage": ["input_tokens": usage.inputTokens, "output_tokens": usage.outputTokens,
                      "cache_read_input_tokens": usage.cacheReadTokens, "cache_creation_input_tokens": usage.cacheWriteTokens],
        ])
        try await event("message_stop", [:])
        connection.cancel()
    }

    func fail(status: Int, message: String) async {
        guard !closed else { return }
        closed = true
        let error: [String: Any] = ["type": Self.errorType(status), "message": message]
        if opening != nil {
            let body = String(decoding: (try? JSONSerialization.data(withJSONObject: ["type": "error", "error": error])) ?? Data(), as: UTF8.self)
            let reason = HTTPURLResponse.localizedString(forStatusCode: status)
            try? await write("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
        } else {
            try? await event("error", ["error": error])
        }
        connection.cancel()
    }

    static func errorType(_ status: Int) -> String {
        switch status {
        case 401: return "authentication_error"
        case 402: return "billing_error"
        case 403: return "permission_error"
        case 413: return "request_too_large"
        case 429: return "rate_limit_error"
        case 400..<500: return "invalid_request_error"
        default: return "api_error"
        }
    }

    private func event(_ name: String, _ object: [String: Any]) async throws {
        try await write(try eventText(name, object))
    }

    private func eventText(_ name: String, _ object: [String: Any]) throws -> String {
        var object = object
        object["type"] = name
        let data = try JSONSerialization.data(withJSONObject: object)
        return "event: \(name)\ndata: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    private func write(_ text: String) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(text.utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
}
