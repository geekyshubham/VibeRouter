import Foundation

/// Reading and writing files that belong to other tools.
enum ToolFile {
    /// The file a symlink finally points at. Writing over the link itself would cut it off from the
    /// dotfiles folder it belongs to.
    static func resolved(_ url: URL) -> URL {
        var current = url
        for _ in 0..<16 {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else { break }
            current = target.hasPrefix("/")
                ? URL(fileURLWithPath: target)
                : current.deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL
        }
        return current
    }

    /// - Parameter mode: Nil keeps the file's current permissions. Files with the access key use 0600.
    static func write(_ data: Data, to url: URL, mode: Int? = 0o600) throws {
        let fm = FileManager.default
        let target = resolved(url)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions] as? Int
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        // Owner-only before any bytes land, then renamed over the target.
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: mode ?? existing ?? 0o600]),
              rename(temp.path, target.path) == 0
        else {
            try? fm.removeItem(at: temp)
            throw CLIHarnessAutoconfigure.AutoconfigureError.cannotWrite(url.path)
        }
    }

    static func write(_ text: String, to url: URL, mode: Int? = 0o600) throws {
        try write(Data(text.utf8), to: url, mode: mode)
    }

    static func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    static func remove(_ url: URL) throws {
        if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// Changes single values in a JSON file and leaves everything else as the user wrote it: comments,
/// key order, spacing and trailing commas.
struct JSONCDocument {
    struct Malformed: Error {}

    private(set) var bytes: [UInt8]

    init(_ text: String) throws {
        bytes = Array(text.utf8)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { bytes = Array("{}\n".utf8) }
        guard root != nil else { throw Malformed() }
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }

    /// JSON5 parsing accepts the comments and trailing commas that JSONC allows.
    var root: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(bytes), options: [.json5Allowed])) as? [String: Any]
    }

    func value(_ path: [String]) -> Any? {
        path.reduce(root as Any?) { ($0 as? [String: Any])?[$1] }
    }

    /// Does nothing when the value is already there, so an unchanged file is never rewritten.
    mutating func set(_ value: Any, at path: [String]) throws {
        if let current = self.value(path), (current as AnyObject).isEqual(value) { return }
        var next = self
        try next.replace(value, at: path)
        guard let written = next.value(path), (written as AnyObject).isEqual(value) else { throw Malformed() }
        self = next
    }

    mutating func remove(_ path: [String]) throws {
        guard value(path) != nil else { return }
        var next = self
        let object = try next.object(at: Array(path.dropLast()))
        guard let index = object.members.lastIndex(where: { $0.key == path.last }) else { throw Malformed() }
        let member = object.members[index]
        var start = member.start, end = member.end
        if let comma = member.comma {
            end = comma + 1
        } else if index > 0, let comma = object.members[index - 1].comma {
            // The last member goes, so the comma before it has nothing left to separate.
            next.bytes.remove(at: comma)
            start -= 1; end -= 1
        }
        while end < next.bytes.count, next.bytes[end] == 0x20 || next.bytes[end] == 0x09 { end += 1 }
        while start > 0, next.bytes[start - 1] == 0x20 || next.bytes[start - 1] == 0x09 { start -= 1 }
        // Take the whole line only when nothing else is on it.
        if start > 0, next.bytes[start - 1] == 0x0A, end < next.bytes.count, next.bytes[end] == 0x0A { start -= 1 }
        next.bytes.removeSubrange(start..<end)
        guard next.root != nil, next.value(path) == nil else { throw Malformed() }
        self = next
    }

    // MARK: Locating values

    private struct Member { let key: String; let start: Int; let valueStart: Int; let end: Int; let comma: Int? }
    private struct Object { let open: Int; let close: Int; let members: [Member] }

    private mutating func replace(_ value: Any, at path: [String]) throws {
        guard let key = path.last else { throw Malformed() }
        let parent = Array(path.dropLast())
        if !parent.isEmpty, !(self.value(parent) is [String: Any]) {
            return try replace([key: value], at: parent)
        }
        let object = try object(at: parent)
        let indent = indentation(of: object, depth: path.count)
        let rendered = Self.render(value, indent: indent)
        if let member = object.members.last(where: { $0.key == key }) {
            bytes.replaceSubrange(member.valueStart..<member.end, with: Array(rendered.utf8))
            return
        }
        let line = "\n" + indent + Self.quoted(key) + ": " + rendered
        if let last = object.members.last {
            if let comma = last.comma {
                bytes.insert(contentsOf: Array(line.utf8), at: comma + 1)
            } else {
                bytes.insert(contentsOf: Array(("," + line).utf8), at: last.end)
            }
        } else {
            let closing = "\n" + String(indent.dropLast(min(indent.count, Self.unit(indent).count)))
            let onOwnLine = bytes[(object.open + 1)..<object.close].contains(0x0A)
            bytes.insert(contentsOf: Array((line + (onOwnLine ? "" : closing)).utf8), at: object.open + 1)
        }
    }

    private func object(at path: [String]) throws -> Object {
        var object = try readObject(at: skipTrivia(0))
        for key in path {
            guard let member = object.members.last(where: { $0.key == key }) else { throw Malformed() }
            object = try readObject(at: member.valueStart)
        }
        return object
    }

    private func readObject(at start: Int) throws -> Object {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "{") else { throw Malformed() }
        var members: [Member] = []
        var index = try skipTrivia(start + 1)
        while index < bytes.count, bytes[index] != UInt8(ascii: "}") {
            let keyEnd = try skipValue(index)
            guard let key = (try? JSONSerialization.jsonObject(with: Data(bytes[index..<keyEnd]), options: [.fragmentsAllowed])) as? String
            else { throw Malformed() }
            let colon = try skipTrivia(keyEnd)
            guard colon < bytes.count, bytes[colon] == UInt8(ascii: ":") else { throw Malformed() }
            let valueStart = try skipTrivia(colon + 1)
            let end = try skipValue(valueStart)
            var next = try skipTrivia(end)
            var comma: Int?
            if next < bytes.count, bytes[next] == UInt8(ascii: ",") {
                comma = next
                next = try skipTrivia(next + 1)
            }
            members.append(Member(key: key, start: index, valueStart: valueStart, end: end, comma: comma))
            index = next
        }
        guard index < bytes.count else { throw Malformed() }
        return Object(open: start, close: index, members: members)
    }

    private func skipTrivia(_ start: Int) throws -> Int {
        var index = start
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            case 0xEF where index == 0: index += 3
            case UInt8(ascii: "/"):
                guard index + 1 < bytes.count else { throw Malformed() }
                if bytes[index + 1] == UInt8(ascii: "/") {
                    while index < bytes.count, bytes[index] != 0x0A { index += 1 }
                } else {
                    index += 2
                    while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) { index += 1 }
                    index += 2
                }
            default: return index
            }
        }
        return index
    }

    private func skipValue(_ start: Int) throws -> Int {
        guard start < bytes.count else { throw Malformed() }
        var index = start
        switch bytes[start] {
        case UInt8(ascii: "\""):
            index += 1
            while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
            guard index < bytes.count else { throw Malformed() }
            return index + 1
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            repeat {
                index = try skipTrivia(index)
                guard index < bytes.count else { throw Malformed() }
                switch bytes[index] {
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; index += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1; index += 1
                case UInt8(ascii: "\""): index = try skipValue(index)
                default: index += 1
                }
            } while depth > 0
            return index
        default:
            let stops = Set(",}]/ \t\r\n:".utf8)
            while index < bytes.count, !stops.contains(bytes[index]) { index += 1 }
            guard index > start else { throw Malformed() }
            return index
        }
    }

    // MARK: Writing values

    private func indentation(of object: Object, depth: Int) -> String {
        if let first = object.members.first {
            var lineStart = first.start
            while lineStart > 0, bytes[lineStart - 1] == 0x20 || bytes[lineStart - 1] == 0x09 { lineStart -= 1 }
            if lineStart > 0, bytes[lineStart - 1] == 0x0A {
                return String(decoding: bytes[lineStart..<first.start], as: UTF8.self)
            }
        }
        return String(repeating: "  ", count: depth)
    }

    private static func unit(_ indent: String) -> String { indent.contains("\t") ? "\t" : "  " }

    private static func quoted(_ text: String) -> String { leaf(text) }

    private static func leaf(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    static func render(_ value: Any, indent: String = "") -> String {
        let inner = indent + unit(indent)
        if let object = value as? [String: Any], !object.isEmpty {
            let rows = object.keys.sorted().map { inner + quoted($0) + ": " + render(object[$0]!, indent: inner) }
            return "{\n" + rows.joined(separator: ",\n") + "\n" + indent + "}"
        }
        if let list = value as? [Any], !list.isEmpty {
            return "[\n" + list.map { inner + render($0, indent: inner) }.joined(separator: ",\n") + "\n" + indent + "]"
        }
        return leaf(value)
    }
}

/// Line edits to a TOML file. Only the keys and tables named are touched.
struct TOMLDocument {
    private struct Line { var text: String; var table: [String]; var key: String?; var isHeader = false; var isBlank = false }

    private var lines: [Line] = []

    init(_ text: String) {
        var table: [String] = []
        var scanner = StatementScanner()
        for raw in text.components(separatedBy: "\n") {
            let continues = scanner.isInsideValue
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var line = Line(text: raw, table: table, key: nil)
            if !continues, trimmed.hasPrefix("[") {
                table = Self.path(trimmed.drop { $0 == "[" }.prefix { $0 != "]" })
                line.table = table
                line.isHeader = true
            } else if !continues, trimmed.isEmpty || trimmed.hasPrefix("#") {
                line.isBlank = true
            } else {
                if !continues { line.key = Self.path(trimmed.prefix { $0 != "=" }).joined(separator: ".") }
                scanner.consume(raw)
            }
            lines.append(line)
        }
    }

    var text: String { lines.map(\.text).joined(separator: "\n") }

    func hasTable(_ table: [String]) -> Bool { lines.contains { $0.isHeader && $0.table == table } }

    /// Every table that sets `key`, with its string value.
    func strings(forKey key: String) -> [(table: [String], value: String)] {
        lines.filter { $0.key == key }.map { ($0.table, Self.string($0.text)) }
    }

    func string(_ key: String, in table: [String] = []) -> String? {
        strings(forKey: key).first { $0.table == table }?.value
    }

    /// Top-level keys go above the first table. Written after it, they would belong to that table.
    mutating func set(_ key: String, to value: String, in table: [String] = []) {
        let statement = "\(key) = \(JSONCDocument.render(value))"
        if let index = lines.firstIndex(where: { $0.key == key && $0.table == table }) {
            lines.removeSubrange(statementRange(at: index))
            lines.insert(Line(text: statement, table: table, key: key), at: index)
            return
        }
        if let last = lines.lastIndex(where: { $0.key != nil && $0.table == table }) {
            lines.insert(Line(text: statement, table: table, key: key), at: statementRange(at: last).upperBound)
        } else if table.isEmpty {
            lines.insert(Line(text: statement, table: table, key: key), at: 0)
        } else if let header = lines.firstIndex(where: { $0.isHeader && $0.table == table }) {
            lines.insert(Line(text: statement, table: table, key: key), at: header + 1)
        } else {
            while lines.last?.text.isEmpty == true { lines.removeLast() }
            if !lines.isEmpty { lines.append(Line(text: "", table: [], key: nil, isBlank: true)) }
            lines.append(Line(text: "[\(table.joined(separator: "."))]", table: table, key: nil, isHeader: true))
            lines.append(Line(text: statement, table: table, key: key))
            lines.append(Line(text: "", table: table, key: nil, isBlank: true))
        }
    }

    mutating func removeKey(_ key: String, in table: [String]) {
        while let index = lines.firstIndex(where: { $0.key == key && $0.table == table }) {
            lines.removeSubrange(statementRange(at: index))
        }
    }

    /// Removes the table and its sub-tables. Comments just above the next table stay with that table.
    mutating func removeTable(_ table: [String]) {
        while var start = lines.firstIndex(where: { $0.isHeader && $0.table.starts(with: table) }) {
            var end = start + 1
            while end < lines.count, !lines[end].isHeader { end += 1 }
            if end < lines.count {
                while end > start + 1, lines[end - 1].isBlank { end -= 1 }
                // One empty line is enough where the table was.
                while start > 0, lines[start - 1].text.isEmpty, lines[end].text.isEmpty { start -= 1 }
            }
            lines.removeSubrange(start..<end)
        }
    }

    mutating func removeComment(_ text: String) {
        lines.removeAll { $0.isBlank && $0.text.trimmingCharacters(in: .whitespaces) == text }
    }

    private func statementRange(at index: Int) -> Range<Int> {
        var end = index + 1
        while end < lines.count, lines[end].key == nil, !lines[end].isHeader, !lines[end].isBlank { end += 1 }
        return index..<end
    }

    private static func string(_ statement: String) -> String {
        let value = statement.drop { $0 != "=" }.dropFirst().trimmingCharacters(in: .whitespaces)
        guard let quote = value.first, quote == "\"" || quote == "'" else { return String(value.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces) }
        return String(value.dropFirst().prefix { $0 != quote })
    }

    /// Splits `model_providers."my.name"` on the dots outside quotes.
    private static func path(_ text: some StringProtocol) -> [String] {
        var parts = [""], quote: Character?
        for character in text {
            if let open = quote {
                if character == open { quote = nil } else { parts[parts.count - 1].append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "." {
                parts.append("")
            } else if !character.isWhitespace {
                parts[parts.count - 1].append(character)
            }
        }
        return parts
    }

    /// Knows whether a line ends inside a multi-line string or array, where `[` is not a table.
    private struct StatementScanner {
        private var depth = 0
        private var multiline: String?
        var isInsideValue: Bool { depth > 0 || multiline != nil }

        mutating func consume(_ line: String) {
            var rest = Substring(line)
            while let character = rest.first {
                if let open = multiline {
                    if rest.hasPrefix(open) { multiline = nil; rest = rest.dropFirst(3) }
                    else { rest = rest.dropFirst(character == "\\" && open == "\"\"\"" ? 2 : 1) }
                } else if rest.hasPrefix("\"\"\"") || rest.hasPrefix("'''") {
                    multiline = String(rest.prefix(3)); rest = rest.dropFirst(3)
                } else if character == "\"" || character == "'" {
                    rest = rest.dropFirst()
                    while let inner = rest.first, inner != character { rest = rest.dropFirst(inner == "\\" && character == "\"" ? 2 : 1) }
                    rest = rest.dropFirst()
                } else if character == "#" {
                    return
                } else {
                    if character == "[" || character == "{" { depth += 1 }
                    if character == "]" || character == "}" { depth = max(0, depth - 1) }
                    rest = rest.dropFirst()
                }
            }
        }
    }
}

/// What VibeRouter replaced in other tools' settings, so Disconnect can put it back. It can hold a
/// key the user had before, so it is owner-only.
struct ToolLedger {
    private let url: URL
    private(set) var root: [String: Any]

    static func url(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/VibeRouter/tool-connections.json")
    }

    init(home: URL) {
        url = Self.url(home: home)
        root = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    /// The port the configs were last written for, so a port change can find and move them.
    var port: Int? { root["port"] as? Int }

    /// Nil until the user, or the first look at an upgraded install, decides.
    var t3Enabled: Bool? { root["t3Enabled"] as? Bool }

    func has(_ tool: String) -> Bool { root[tool] != nil }

    enum Previous { case unknown, absent, value(Any) }

    func previous(_ tool: String, _ key: String) -> Previous {
        guard let value = (root[tool] as? [String: Any])?[key] else { return .unknown }
        return value is NSNull ? .absent : .value(value)
    }

    /// Only the first value counts: after that, the setting holds what VibeRouter wrote.
    mutating func remember(_ tool: String, _ key: String, _ value: Any?) {
        var entries = root[tool] as? [String: Any] ?? [:]
        guard entries[key] == nil else { return }
        entries[key] = value ?? NSNull()
        root[tool] = entries
    }

    mutating func set(_ key: String, _ value: Any?) { root[key] = value }

    func save() throws {
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard data != (try? Data(contentsOf: url)) else { return }
        try ToolFile.write(data, to: url)
    }
}
