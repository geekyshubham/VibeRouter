import Foundation

/// The few changes the proxy makes to a request before passing it on.
enum ProxyRequestRewriter {
    struct Result {
        var body: Data
        var model: String?
        var usesCopilotAlias = false
        /// The request asks for thinking, so the interleaved-thinking beta header is added.
        var wantsThinkingHeader = false
    }

    private static let tokenCap = 32_000
    private static let minimumHeadroom = 1024

    static func rewrite(_ body: Data, path: String, headers: [(String, String)]) -> Result {
        guard var json = JSONEdit(body) else { return Result(body: body) }
        var result = Result(body: body, model: json.string("model"))
        guard let requested = result.model else { return result }
        var changed = false

        if let canonical = ModelAliasMapper.canonicalModel(for: requested) {
            json.set("model", to: canonical)
            result.model = canonical
            result.usesCopilotAlias = true
            changed = true
        }
        if applyThinkingSuffix(to: &json) {
            result.model = json.string("model")
            result.wantsThinkingHeader = true
            changed = true
        } else if let model = result.model, isClaude(model), model.hasSuffix("-thinking") || model.contains("-thinking("),
                  !ThinkingProxy.preservesClaudeProtocol(body: String(decoding: body, as: UTF8.self), headers: headers) {
            // The backend reads this suffix itself; only the header is missing.
            result.wantsThinkingHeader = true
        }
        // The Anthropic API takes cache hints. OpenAI-style providers answer 400 to the unknown field.
        if !path.contains("/messages"), body.firstRange(of: Data("\"cache_control\"".utf8)) != nil {
            json.remove("cache_control", fromItemsIn: ["messages", "tools", "input", "system"])
            changed = true
        }
        if changed { result.body = json.data }
        return result
    }

    static func isClaude(_ model: String) -> Bool {
        model.hasPrefix("claude-") || model.hasPrefix("gemini-claude-")
    }

    /// Claude 4.6 and later choose their own thinking budget and refuse a fixed one.
    /// A name without a version is a "latest" alias, so it counts as current.
    static func usesAdaptiveThinking(_ model: String) -> Bool {
        guard let name = model.range(of: "claude-").map({ model[$0.upperBound...] }) else { return false }
        let parts = name.split(whereSeparator: { "-.".contains($0) }).map { Int($0) }
        guard let index = parts.firstIndex(where: { $0 != nil }), let major = parts[index] else { return true }
        // A long number after the version is a release date, not a minor version.
        let minor = parts.indices.contains(index + 1) ? parts[index + 1].flatMap { $0 < 100 ? $0 : nil } ?? 0 : 0
        return (major, minor) >= (4, 6)
    }

    /// Turns `<model>-thinking-<tokens>` into the plain model name plus a `thinking` field.
    private static func applyThinkingSuffix(to json: inout JSONEdit) -> Bool {
        guard let model = json.string("model"), isClaude(model),
              let suffix = model.range(of: "-thinking-", options: .backwards), suffix.upperBound < model.endIndex else { return false }
        // Antigravity's own names end in "-thinking", so only the number goes.
        let clean = model.hasPrefix("gemini-") ? model[..<suffix.lowerBound] + "-thinking" : model[..<suffix.lowerBound]
        json.set("model", to: String(clean))
        guard let requested = Int(model[suffix.upperBound...]), requested > 0 else { return true }

        if usesAdaptiveThinking(String(clean)) {
            json.set("thinking", toJSON: #"{"type":"adaptive"}"#)
            return true
        }
        let budget = min(requested, tokenCap - 1)
        json.set("thinking", toJSON: #"{"type":"enabled","budget_tokens":\#(budget)}"#)
        // The answer limit includes the thinking, so it has to be larger.
        let needed = min(budget + max(minimumHeadroom, budget / 10), tokenCap)
        let limits = ["max_tokens", "max_output_tokens"].filter { json.raw($0) != nil }
        for key in limits.isEmpty ? ["max_tokens"] : limits where (json.integer(key) ?? 0) <= budget {
            json.set(key, toJSON: String(needed))
        }
        return true
    }
}
