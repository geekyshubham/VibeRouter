import Compression
import Foundation

/// The request line and headers of one HTTP/1 request. Text is kept as Latin-1 so every byte
/// a client sends reaches the backend unchanged.
struct ProxyRequestHead: Equatable {
    var method: String
    var target: String
    var version: String
    var headers: [(String, String)]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.method == rhs.method && lhs.target == rhs.target && lhs.version == rhs.version
            && lhs.headers.elementsEqual(rhs.headers, by: ==)
    }

    enum BodyLength: Equatable { case none, length(Int), chunked, invalid }

    static let terminator = Data("\r\n\r\n".utf8)

    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[1].hasPrefix("/") || parts[1] == "*", parts[2].hasPrefix("HTTP/1.") else { return nil }
        method = String(parts[0])
        target = String(parts[1])
        version = String(parts[2])
        headers = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = String(line[..<colon])
            // A name with a space is a folded or smuggled header line.
            guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { return nil }
            headers.append((name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
    }

    init(method: String, target: String, version: String = "HTTP/1.1", headers: [(String, String)]) {
        (self.method, self.target, self.version, self.headers) = (method, target, version, headers)
    }

    var path: String { String(target.prefix { $0 != "?" }) }

    func values(_ name: String) -> [String] {
        headers.filter { $0.0.caseInsensitiveCompare(name) == .orderedSame }.map(\.1)
    }

    func value(_ name: String) -> String? { values(name).first }

    /// Whether a comma-separated header lists `token`.
    func lists(_ token: String, in name: String) -> Bool {
        values(name).contains { value in
            value.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(token) == .orderedSame }
        }
    }

    var isWebSocketUpgrade: Bool { lists("upgrade", in: "Connection") && lists("websocket", in: "Upgrade") }

    var bodyLength: BodyLength {
        let lengths = Set(values("Content-Length"))
        let encodings = values("Transfer-Encoding")
        if !encodings.isEmpty {
            // Both headers together is how requests are smuggled past a proxy.
            guard lengths.isEmpty, encodings.count == 1, encodings[0].lowercased() == "chunked" else { return .invalid }
            return .chunked
        }
        guard let length = lengths.first else { return .none }
        guard lengths.count == 1, !length.isEmpty, length.allSatisfy({ $0.isASCII && $0.isNumber }), let count = Int(length) else { return .invalid }
        return .length(count)
    }

    func serialized(body: Data = Data()) -> Data {
        var text = "\(method) \(target) \(version)\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "\r\n"
        return (text.data(using: .isoLatin1) ?? Data(text.utf8)) + body
    }
}

/// Decodes a chunked request body as it arrives.
struct ChunkedBodyDecoder {
    enum Failure: Error { case malformed, tooLarge }

    private(set) var body = Data()
    private(set) var isComplete = false
    private var pending = Data()
    private var remaining = 0
    private var readingTrailers = false
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    mutating func append(_ data: Data) throws {
        pending.append(data)
        var cursor = pending.startIndex
        defer { pending = Data(pending[cursor...]) }
        while !isComplete {
            if remaining > 0 {
                // The chunk and the line break that closes it.
                let available = min(remaining, pending.endIndex - cursor)
                guard available > 0 else { return }
                let content = min(available, max(0, remaining - 2))
                body.append(pending[cursor..<(cursor + content)])
                let ending = pending[(cursor + content)..<(cursor + available)]
                guard ending.elementsEqual(Data("\r\n".utf8).suffix(remaining - content).prefix(ending.count)) else { throw Failure.malformed }
                cursor += available
                remaining -= available
                continue
            }
            guard let end = pending[cursor...].firstRange(of: Data("\r\n".utf8)) else {
                if pending.endIndex - cursor > 8192 { throw Failure.malformed }
                return
            }
            let line = String(decoding: pending[cursor..<end.lowerBound], as: UTF8.self)
            cursor = end.upperBound
            if readingTrailers {
                isComplete = line.isEmpty
                continue
            }
            let digits = line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
            guard !digits.isEmpty, digits.allSatisfy(\.isHexDigit), let size = Int(digits, radix: 16) else { throw Failure.malformed }
            guard size <= limit - body.count else { throw Failure.tooLarge }
            if size == 0 { readingTrailers = true } else { remaining = size + 2 }
        }
    }
}

/// The error body a tool expects depends on which API it called.
enum ProxyErrorFormat {
    case anthropic, openAI

    init(path: String) {
        self = path.contains("/messages") ? .anthropic : .openAI
    }

    func body(status: Int, message: String) -> Data {
        let type: String
        switch status {
        case 401: type = "authentication_error"
        case 403: type = "permission_error"
        case 404: type = "not_found_error"
        case 413: type = self == .anthropic ? "request_too_large" : "invalid_request_error"
        case 400..<500: type = "invalid_request_error"
        default: type = self == .anthropic ? "api_error" : "server_error"
        }
        let object: [String: Any]
        switch self {
        case .anthropic: object = ["type": "error", "error": ["type": type, "message": message]]
        case .openAI: object = ["error": ["type": type, "message": message, "code": NSNull(), "param": NSNull()] as [String: Any]]
        }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}

enum ProxyResponse {
    static func data(status: Int, contentType: String = "application/json", headers: [(String, String)] = [], body: Data) -> Data {
        let reasons = [
            200: "OK", 302: "Found", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 408: "Request Timeout",
            413: "Content Too Large", 431: "Request Header Fields Too Large", 502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout",
        ]
        var text = "HTTP/1.1 \(status) \(reasons[status] ?? "Status")\r\n"
        if !body.isEmpty { text += "Content-Type: \(contentType)\r\n" }
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(text.utf8) + body
    }

    /// The status code in the first bytes of a response.
    static func status(in data: Data) -> Int? {
        let line = data.prefix(12)
        guard line.count == 12, line.starts(with: Data("HTTP/1.".utf8)) else { return nil }
        return Int(String(decoding: line.suffix(3), as: UTF8.self))
    }
}

enum GzipBody {
    enum Failure: Error { case malformed, tooLarge }

    /// The backend cannot read gzip requests, and edits need the plain text anyway.
    static func decoded(_ data: Data, limit: Int) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { throw Failure.malformed }
        let flags = bytes[3]
        var start = 10
        if flags & 4 != 0 {
            guard start + 2 <= bytes.count else { throw Failure.malformed }
            start += 2 + Int(bytes[start]) + Int(bytes[start + 1]) << 8
        }
        for flag in [UInt8(8), 16] where flags & flag != 0 {
            guard start < bytes.count, let end = bytes[start...].firstIndex(of: 0) else { throw Failure.malformed }
            start = end + 1
        }
        if flags & 2 != 0 { start += 2 }
        guard start < bytes.count else { throw Failure.malformed }

        var output = Data()
        do {
            let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
                guard let chunk else { return }
                guard output.count + chunk.count <= limit else { throw Failure.tooLarge }
                output.append(chunk)
            }
            // In pieces, so a tiny request that expands to gigabytes stops at the limit.
            var offset = start
            while offset < bytes.count {
                let end = min(offset + 65_536, bytes.count)
                try filter.write(Data(bytes[offset..<end]))
                offset = end
            }
            try filter.finalize()
        } catch Failure.tooLarge {
            throw Failure.tooLarge
        } catch {
            throw Failure.malformed
        }
        return output
    }
}
