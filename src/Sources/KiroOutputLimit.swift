import Foundation

/// Kiro has no output limit or stop sequences, so `max_tokens` and `stop_sequences`
/// are applied to its reply here, and generation is cancelled once one is reached.
struct KiroOutputLimit {
    /// Kiro does not report tokens while it writes. Few tokens are longer than this,
    /// so a reply is never cut before the limit the client asked for.
    private static let bytesPerToken = 5

    private let maxBytes: Int
    private let stops: [String]
    private var bytes = 0
    /// Text that may turn out to be the start of a stop sequence.
    private var held = ""
    private(set) var stopReason: String?
    private(set) var stopSequence: String?

    /// `fields` is what `fields(from:)` returned; nil means no limit.
    init(_ fields: [String: Any]?) {
        let tokens = fields?["maxTokens"] as? Int ?? 0
        maxBytes = tokens > 0 && tokens < Int.max / Self.bytesPerToken ? tokens * Self.bytesPerToken : Int.max
        stops = fields?["stopSequences"] as? [String] ?? []
    }

    static func fields(from root: [String: Any]) -> [String: Any] {
        var fields: [String: Any] = [:]
        if let tokens = root["max_tokens"] as? Int, tokens > 0 { fields["maxTokens"] = tokens }
        let stops = (root["stop_sequences"] as? [String] ?? []).filter { !$0.isEmpty }
        if !stops.isEmpty { fields["stopSequences"] = stops }
        return fields
    }

    var reached: Bool { stopReason != nil }

    /// The part of `frame` the client may see.
    mutating func admit(_ frame: KiroDirectProvider.Frame) -> KiroDirectProvider.Frame {
        if frame.eventType == "toolUseEvent" {
            bytes += (frame.payload["input"] as? String ?? "").utf8.count
            if bytes > maxBytes { stopReason = "max_tokens" }
            return frame
        }
        guard frame.eventType == "assistantResponseEvent", let text = frame.payload["content"] as? String else { return frame }
        var payload = frame.payload
        payload["content"] = admit(text)
        return KiroDirectProvider.Frame(eventType: frame.eventType, payload: payload)
    }

    /// Text still held back when the reply ended without completing a stop sequence.
    mutating func flush() -> KiroDirectProvider.Frame? {
        guard !reached, !held.isEmpty else { return nil }
        let text = counted(held)
        held = ""
        return KiroDirectProvider.Frame(eventType: "assistantResponseEvent", payload: ["content": text])
    }

    private mutating func admit(_ text: String) -> String {
        guard !reached else { return "" }
        guard !stops.isEmpty else { return counted(text) }
        held += text
        let hits = stops.compactMap { stop in held.range(of: stop, options: .literal).map { (stop, $0.lowerBound) } }
        if let (stop, start) = hits.min(by: { $0.1 < $1.1 }) {
            let visible = counted(String(held[..<start]))
            held = ""
            if !reached { stopReason = "stop_sequence"; stopSequence = stop }
            return visible
        }
        let keep = stops.map { stop in
            (1..<max(2, stop.count)).last { held.hasSuffix(String(stop.prefix($0))) && $0 < stop.count } ?? 0
        }.max() ?? 0
        let visible = String(held.dropLast(keep))
        held = String(held.suffix(keep))
        return counted(visible)
    }

    private mutating func counted(_ text: String) -> String {
        let size = text.utf8.count
        guard size > maxBytes - bytes else { bytes += size; return text }
        stopReason = "max_tokens"
        var room = maxBytes - bytes
        bytes = maxBytes
        return String(text.prefix { character in
            room -= String(character).utf8.count
            return room >= 0
        })
    }
}
