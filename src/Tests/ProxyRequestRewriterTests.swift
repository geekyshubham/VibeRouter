import XCTest
@testable import CLIProxyMenuBar

final class ProxyRequestRewriterTests: XCTestCase {
    private func rewrite(_ json: String, path: String = "/v1/messages", headers: [(String, String)] = []) -> (body: String, result: ProxyRequestRewriter.Result) {
        let result = ProxyRequestRewriter.rewrite(Data(json.utf8), path: path, headers: headers)
        return (String(decoding: result.body, as: UTF8.self), result)
    }

    func testNumbersOrderAndSpacingSurviveAnEdit() {
        let result = rewrite(#"{ "z":1.0, "big":12345678901234567890, "model" : "ghcp-op-46", "a":[1e3,"\u00e9"] }"#)
        XCTAssertEqual(result.body, #"{ "z":1.0, "big":12345678901234567890, "model" : "claude-opus-4.6", "a":[1e3,"\u00e9"] }"#)
        XCTAssertTrue(result.result.usesCopilotAlias)
    }

    func testARequestThatNeedsNoChangeIsPassedOnByteForByte() {
        let json = #"{"model":"claude-opus-5-5", "messages":[{"role":"user","content":[{"type":"text","text":"hi","cache_control":{"type":"ephemeral"}}]}]}"#
        XCTAssertEqual(rewrite(json).body, json, "the Anthropic API takes cache hints")
        let binary = Data([0x1f, 0x00, 0xff, 0xfe, 0x7b])
        XCTAssertEqual(ProxyRequestRewriter.rewrite(binary, path: "/v1/images/edits", headers: []).body, binary)
    }

    func testCacheHintsAreRemovedOnlyFromFormatsThatRejectThem() {
        let json = #"{"model":"gpt-6","messages":[{"role":"user","content":[{"type":"text","text":"say \"cache_control\"","cache_control":{"type":"ephemeral"}}]}],"tools":[{"type":"function","cache_control":{"type":"ephemeral"},"function":{"name":"f","parameters":{"properties":{"n":{"type":"number"}}}}}]}"#
        let body = rewrite(json, path: "/v1/chat/completions").body
        XCTAssertEqual(body, #"{"model":"gpt-6","messages":[{"role":"user","content":[{"type":"text","text":"say \"cache_control\""}]}],"tools":[{"type":"function","function":{"name":"f","parameters":{"properties":{"n":{"type":"number"}}}}}]}"#)
    }

    func testThinkingSuffixFollowsTheModelVersionNotAList() throws {
        for model in ["claude-opus-4-6", "claude-sonnet-5-5", "claude-opus-6", "claude-haiku-latest", "claude-opus-4.7"] {
            XCTAssertTrue(ProxyRequestRewriter.usesAdaptiveThinking(model), model)
            let result = rewrite(#"{"model":"\#(model)-thinking-9000","max_tokens":100}"#)
            XCTAssertEqual(result.result.model, model)
            XCTAssertTrue(result.body.contains(#""thinking":{"type":"adaptive"}"#), result.body)
        }
        for model in ["claude-opus-4-5-20251101", "claude-sonnet-4-20250514", "claude-3-7-sonnet-20250219", "claude-opus-4-1"] {
            XCTAssertFalse(ProxyRequestRewriter.usesAdaptiveThinking(model), model)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: rewrite(#"{"model":"\#(model)-thinking-9000","max_tokens":100}"#).result.body) as? [String: Any])
            XCTAssertEqual((body["thinking"] as? [String: Any])?["budget_tokens"] as? Int, 9000)
            XCTAssertGreaterThan(body["max_tokens"] as? Int ?? 0, 9000, "the limit has to include the thinking")
        }
        XCTAssertEqual(rewrite(#"{"model":"gemini-claude-opus-4-5-thinking-5000"}"#).result.model, "gemini-claude-opus-4-5-thinking")
    }

    func testChunkedBodyIsReadAcrossArbitrarySplits() throws {
        let wire = Data("4;name=x\r\nWiki\r\n5\r\npedia\r\n0\r\nTrailer: 1\r\n\r\n".utf8)
        for size in 1...wire.count {
            var decoder = ChunkedBodyDecoder(limit: 100)
            for start in stride(from: 0, to: wire.count, by: size) { try decoder.append(wire[start..<min(start + size, wire.count)]) }
            XCTAssertTrue(decoder.isComplete)
            XCTAssertEqual(decoder.body, Data("Wikipedia".utf8))
        }
        for bad in ["zz\r\nab\r\n", "2\r\nabXX", "-1\r\n"] {
            var decoder = ChunkedBodyDecoder(limit: 100), failed = false
            do { try decoder.append(Data(bad.utf8)) } catch { failed = true }
            XCTAssertTrue(failed, bad)
        }
        var small = ChunkedBodyDecoder(limit: 3), refused = false
        do { try small.append(wire) } catch { refused = true }
        XCTAssertTrue(refused, "a body over the limit is refused")
    }

    func testAmbiguousBodyLengthsAreRefused() throws {
        for headers in ["Content-Length: 5\r\nTransfer-Encoding: chunked", "Content-Length: 5\r\nContent-Length: 6", "Content-Length: -1", "Transfer-Encoding: gzip"] {
            let head = try XCTUnwrap(ProxyRequestHead(Data("POST /v1/messages HTTP/1.1\r\n\(headers)".utf8)))
            XCTAssertEqual("\(head.bodyLength)", "invalid", headers)
        }
    }
}
