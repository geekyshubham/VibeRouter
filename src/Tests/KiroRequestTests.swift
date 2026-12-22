import CoreGraphics
import CoreText
import ImageIO
import Network
import PDFKit
import XCTest
@testable import CLIProxyMenuBar

final class KiroRequestTests: XCTestCase {
    private typealias Object = [String: Any]

    private func translate(_ messages: [Object], _ extra: Object = [:]) throws -> KiroDirectProvider.TranslatedRequest {
        var root = extra
        root["model"] = "kiro/claude-sonnet-5"
        root["messages"] = messages
        let data = try JSONSerialization.data(withJSONObject: root)
        return try XCTUnwrap(KiroDirectProvider.translateRequest(anthropicBody: String(decoding: data, as: UTF8.self)))
    }

    private func current(_ request: KiroDirectProvider.TranslatedRequest) -> Object {
        (request.conversationState["currentMessage"] as? Object)?["userInputMessage"] as? Object ?? [:]
    }

    private func firstTurn(_ request: KiroDirectProvider.TranslatedRequest) -> String {
        let history = request.conversationState["history"] as? [Object] ?? []
        return (history.first?["userInputMessage"] as? Object)?["content"] as? String ?? ""
    }

    private func resultText(_ request: KiroDirectProvider.TranslatedRequest) -> String {
        let results = (current(request)["userInputMessageContext"] as? Object)?["toolResults"] as? [Object] ?? []
        return (results.first?["content"] as? [Object])?.first?["text"] as? String ?? ""
    }

    private func user(_ blocks: [Object]) -> Object { ["role": "user", "content": blocks] }

    private func image(_ data: String) -> Object {
        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": data]]
    }

    private var png: String {
        let context = CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return (data as Data).base64EncodedString()
    }

    private func pdf(_ text: String) -> Object {
        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 400, height: 400)
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &page, nil)!
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 20, y: 200)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text)), context)
        context.endPDFPage()
        context.closePDF()
        return ["type": "document", "title": "report.pdf",
                "source": ["type": "base64", "media_type": "application/pdf", "data": (data as Data).base64EncodedString()]]
    }

    private func toolTurn(_ content: [Object]) -> [Object] {
        [["role": "user", "content": "Look at it"],
         ["role": "assistant", "content": [["type": "tool_use", "id": "t1", "name": "Read", "input": [:]]]],
         user([["type": "tool_result", "tool_use_id": "t1", "content": content]])]
    }

    // MARK: Attachments

    func testToolImageIsSentOnceAndNeverAsText() throws {
        let png = png
        let request = try translate(toolTurn([image(png)]))
        XCTAssertEqual((current(request)["images"] as? [Object])?.count ?? 0, 1)
        XCTAssertEqual(resultText(request), "[Image attached]")
        let sent = String(decoding: try JSONSerialization.data(withJSONObject: request.conversationState, options: .withoutEscapingSlashes), as: UTF8.self)
        XCTAssertEqual(sent.components(separatedBy: png).count, 2)
    }

    func testImageIsNotCountedAsText() throws {
        let plain = try translate(toolTurn([["type": "text", "text": "x"]])).estimatedInputTokens
        let withImage = try translate(toolTurn([image(png)])).estimatedInputTokens
        XCTAssertGreaterThan(withImage, plain + 1_500)
        XCTAssertLessThan(withImage, plain + 1_800)
    }

    func testPDFTextReachesTheModel() throws {
        let attached = try translate([user([pdf("Quarterly total 4711"), ["type": "text", "text": "Summarise it"]])])
        XCTAssertNil(attached.validationError)
        let text = current(attached)["content"] as? String ?? ""
        XCTAssertTrue(text.contains("Quarterly total 4711") && text.contains("report.pdf") && text.contains("Summarise it"))
        XCTAssertTrue(resultText(try translate(toolTurn([pdf("Inside a tool result")]))).contains("Inside a tool result"))
    }

    func testDocumentsLongerThanKiroTakesAreRefused() throws {
        let source = try XCTUnwrap(pdf("Quarterly total 4711")["source"] as? Object)
        let document = try XCTUnwrap(PDFDocument(data: Data(base64Encoded: source["data"] as? String ?? "") ?? Data()))
        XCTAssertTrue(try KiroDocument.text(of: document).contains("4711"))
        XCTAssertNil(try? KiroDocument.text(of: document, maxBytes: 10))

        let long: Object = ["type": "document", "source": ["type": "text", "data": String(repeating: "long ", count: 200_000)]]
        let request = try translate([user([long, ["type": "text", "text": "Read this"]])])
        XCTAssertTrue(request.validationError?.contains("too long") == true)
    }

    func testUnreadableAttachmentInTheNewestMessageIsRefused() throws {
        let blocks: [Object] = [
            image("bm90IGFuIGltYWdl"),
            ["type": "document", "source": ["type": "url", "url": "https://example.com/a.pdf"]],
            ["type": "document", "source": ["type": "base64", "media_type": "application/pdf", "data": "bm90IGEgcGRm"]],
            ["type": "container_upload", "file_id": "f1"],
        ]
        for block in blocks {
            let request = try translate([user([block, ["type": "text", "text": "Read this"]])])
            XCTAssertNotNil(request.validationError, "\(block["type"] ?? "")")
        }
    }

    func testOldUnreadableImageDoesNotBlockTheConversation() throws {
        let request = try translate([
            user([image("bm90IGFuIGltYWdl"), ["type": "text", "text": "What is this?"]]),
            ["role": "assistant", "content": "I cannot tell."],
            ["role": "user", "content": "Go on"],
        ])
        XCTAssertNil(request.validationError)
        XCTAssertTrue(firstTurn(request).contains("could not be read"))
        // The client may not keep the refused answer, so both turns can be user turns.
        XCTAssertNil(try translate([user([image("bm90IGFuIGltYWdl")]), ["role": "user", "content": "Go on"]]).validationError)
    }

    func testUnreadableToolImageIsDescribedToTheModel() throws {
        let request = try translate(toolTurn([image("bm90IGFuIGltYWdl")]))
        XCTAssertNil(request.validationError)
        XCTAssertTrue(resultText(request).contains("Image left out"))
    }

    // MARK: Instructions and settings

    func testLaterSystemMessagesAreKept() throws {
        let request = try translate([
            ["role": "user", "content": "Hello"],
            ["role": "system", "content": "Answer in French"],
            ["role": "assistant", "content": "Bonjour"],
            ["role": "user", "content": "And now?"],
            ["role": "system", "content": [["type": "text", "text": "Be brief"]]],
        ])
        XCTAssertTrue(firstTurn(request).contains("Answer in French"))
        let text = current(request)["content"] as? String ?? ""
        XCTAssertTrue(text.contains("And now?") && text.contains("Be brief"))
    }

    func testSettingsKiroCannotApplyAreRefused() throws {
        let message: [Object] = [["role": "user", "content": "Hi"]]
        for setting in [["temperature": 0.2], ["top_p": 0.5], ["top_k": 40]] as [Object] {
            XCTAssertNotNil(try translate(message, setting).validationError, "\(setting)")
        }
        XCTAssertNil(try translate(message, ["temperature": 1, "top_p": 1, "max_tokens": 50]).validationError)
    }

    func testToolChoice() throws {
        let message: [Object] = [["role": "user", "content": "Hi"]]
        let tools: [Object] = ["Read", "Bash"].map { ["name": $0, "input_schema": ["type": "object"]] }
        func names(_ request: KiroDirectProvider.TranslatedRequest) -> [String] {
            let list = (current(request)["userInputMessageContext"] as? Object)?["tools"] as? [Object] ?? []
            return list.compactMap { ($0["toolSpecification"] as? Object)?["name"] as? String }
        }
        XCTAssertEqual(names(try translate(message, ["tools": tools, "tool_choice": ["type": "none"]])), [])
        let forced = try translate(message, ["tools": tools, "tool_choice": ["type": "tool", "name": "Bash"]])
        XCTAssertEqual(names(forced), ["Bash"])
        XCTAssertTrue((current(forced)["content"] as? String ?? "").contains("calling the tool \"Bash\""))
        XCTAssertEqual(names(try translate(message, ["tools": tools, "tool_choice": ["type": "auto"]])), ["Read", "Bash"])
        XCTAssertNotNil(try translate(message, ["tools": tools, "tool_choice": ["type": "tool", "name": "Nope"]]).validationError)
    }

    private func text(_ text: String) -> KiroDirectProvider.Frame {
        KiroDirectProvider.Frame(eventType: "assistantResponseEvent", payload: ["content": text])
    }

    private func run(_ fields: Object, _ chunks: [String]) -> (String, KiroOutputLimit) {
        var limit = KiroOutputLimit(KiroOutputLimit.fields(from: fields))
        var output = ""
        for chunk in chunks where !limit.reached { output += limit.admit(text(chunk)).payload["content"] as? String ?? "" }
        output += limit.flush()?.payload["content"] as? String ?? ""
        return (output, limit)
    }

    func testStopSequenceSplitAcrossEventsIsHonoured() {
        let (output, limit) = run(["stop_sequences": ["STOP", "##"]], ["one S", "TO", "P two"])
        XCTAssertEqual(output, "one ")
        XCTAssertEqual(limit.stopReason ?? "", "stop_sequence")
        XCTAssertEqual(limit.stopSequence ?? "", "STOP")
        let (kept, open) = run(["stop_sequences": ["STOP"]], ["half a ST", "ORY, ST"])
        XCTAssertEqual(kept, "half a STORY, ST")
        XCTAssertNil(open.stopReason)
    }

    func testMaxTokensCutsTheReplyAndSaysSo() {
        let (output, limit) = run(["max_tokens": 2], ["abcdef", "ghijkl", "more"])
        XCTAssertEqual(output, "abcdefghij")
        XCTAssertEqual(limit.stopReason ?? "", "max_tokens")
        XCTAssertNil(run(["max_tokens": 100], ["short"]).1.stopReason)
        var reply = KiroDirectProvider.assemble(frames: [text("cut"), .init(eventType: "metadataEvent", payload: ["stopReason": "MAX_TOKENS"])])
        XCTAssertEqual(reply.stopReason, "max_tokens")
        reply.cutReason = nil
        XCTAssertEqual(reply.stopReason, "end_turn")
    }

    func testErrorsAreReadable() {
        for (status, raw) in [(400, "{\"reason\":\"INVALID_MODEL_ID\"}"), (402, "{\"reason\":\"MONTHLY_REQUEST_COUNT\"}"),
                              (403, "{\"message\":\"x\"}"), (500, "InternalServerException: {}")] {
            let message = KiroDirectProvider.plainMessage(status: status, message: raw)
            XCTAssertFalse(message.contains("{") || message.contains("_") || message.contains("Exception"), message)
        }
        XCTAssertEqual(KiroDirectProvider.plainMessage(status: 502, message: "Kiro stopped."), "Kiro stopped.")
    }

    // MARK: Trimming

    func testTrimmingMeasuresEachTurnOnce() throws {
        var messages: [Object] = []
        for index in 0..<1_500 {
            messages.append(["role": "user", "content": "q\(index) " + String(repeating: "x/é", count: 200)])
            messages.append(["role": "assistant", "content": "a\(index)"])
        }
        messages.append(["role": "user", "content": "latest"])
        let payload = KiroDirectProvider.requestPayload(conversationState: try translate(messages, ["system": "KEEP \"this\"/"]).conversationState)
        let started = Date()
        let limit = 300_000
        let trimmed = KiroDirectProvider.trimHistory(in: payload, systemPrompt: "KEEP \"this\"/", maxBytes: limit)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        let size = KiroDirectProvider.payloadByteCount(trimmed)
        XCTAssertLessThanOrEqual(size, limit)
        // Removing one pair more than needed would lose context for nothing.
        XCTAssertGreaterThan(size, limit - 1_500)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: trimmed), as: UTF8.self)
        XCTAssertEqual(json.components(separatedBy: "KEEP").count, 2)
    }

    // MARK: Streaming

    /// Runs `body` against the real writer and returns the raw bytes a client receives.
    private func response(holdLimit: TimeInterval = 25, _ body: @escaping (KiroClientStream) async throws -> Void) async throws -> String {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task {
                let stream = KiroClientStream(connection: connection, holdLimit: holdLimit)
                try await stream.start(model: "kiro/auto", messageID: "msg_test", inputTokens: 5)
                try await body(stream)
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        while listener.port == nil || listener.port?.rawValue == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        let client = NWConnection(host: "127.0.0.1", port: listener.port!, using: .tcp)
        client.start(queue: .global())
        var received = Data()
        while true {
            let (data, done): (Data?, Bool) = await withCheckedContinuation { continuation in
                client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                    continuation.resume(returning: (data, complete || error != nil))
                }
            }
            if let data { received.append(data) }
            if done { break }
        }
        client.cancel()
        return String(decoding: received, as: UTF8.self)
    }

    func testFailureBeforeTheFirstTokenIsARealHTTPError() async throws {
        let raw = try await response { stream in
            try await stream.ping()
            try await stream.consume(.init(eventType: "metadataEvent", payload: [:]))
            await stream.fail(status: 429, message: "Wait a minute.")
        }
        XCTAssertTrue(raw.hasPrefix("HTTP/1.1 429 "), raw)
        XCTAssertTrue(raw.contains("rate_limit_error") && raw.contains("Wait a minute."))
        XCTAssertFalse(raw.contains("message_start"))
    }

    func testFailureAfterTextStaysInTheStream() async throws {
        let raw = try await response { stream in
            try await stream.consume(self.text("hello"))
            await stream.fail(status: 502, message: "Kiro stopped.")
        }
        XCTAssertTrue(raw.hasPrefix("HTTP/1.1 200 "), raw)
        XCTAssertTrue(raw.contains("event: message_start") && raw.contains("hello") && raw.contains("event: error"))
    }

    func testLongSilenceOpensTheStreamSoPingsReachTheClient() async throws {
        let raw = try await response(holdLimit: 0) { stream in
            try await stream.ping()
            var reply = KiroDirectProvider.AssembledReply()
            reply.text = "x"
            reply.cutReason = "max_tokens"
            try await stream.finish(reply: reply, usage: .init(inputTokens: 5, outputTokens: 1, cacheReadTokens: 0, cacheWriteTokens: 0, source: .payloadBytes))
        }
        XCTAssertTrue(raw.contains("event: message_start") && raw.contains("event: ping"))
        XCTAssertTrue(raw.contains("\"max_tokens\"") && raw.contains("event: message_stop"))
    }
}
