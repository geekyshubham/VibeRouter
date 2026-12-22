import Foundation

/// Changes single fields of a JSON object in place. Decoding and re-encoding a request would turn
/// 0.1 into 0.10000000000000001 and reorder keys, which also changes the prompt cache key.
struct JSONEdit {
    private(set) var data: Data

    struct Member: Equatable {
        let key: String
        /// From the opening quote of the key to the end of the value.
        let range: Range<Int>
        let value: Range<Int>
    }

    /// Nil when the body is not a JSON object.
    init?(_ data: Data) {
        // Offsets below count from zero, which a slice does not.
        self.data = data.startIndex == 0 ? data : Data(data)
        guard let start = Self.nonSpace(self.data, from: 0), self.data[start] == UInt8(ascii: "{"),
              Self.members(of: self.data, objectAt: start) != nil else { return nil }
    }

    var members: [Member] {
        guard let start = Self.nonSpace(data, from: 0) else { return [] }
        return Self.members(of: data, objectAt: start) ?? []
    }

    func raw(_ key: String) -> Data? {
        members.first { $0.key == key }.map { data.subdata(in: $0.value) }
    }

    func string(_ key: String) -> String? {
        raw(key).flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) as? String }
    }

    func integer(_ key: String) -> Int? {
        raw(key).flatMap { Int(String(decoding: $0, as: UTF8.self)) }
    }

    mutating func set(_ key: String, toJSON json: String) {
        if let member = members.first(where: { $0.key == key }) {
            data.replaceSubrange(member.value, with: Data(json.utf8))
        } else if let start = Self.nonSpace(data, from: 0) {
            let separator = members.isEmpty ? "" : ","
            data.insert(contentsOf: Data("\"\(key)\":\(json)\(separator)".utf8), at: start + 1)
        }
    }

    mutating func set(_ key: String, to string: String) {
        guard let encoded = try? JSONEncoder().encode(string) else { return }
        set(key, toJSON: String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/"))
    }

    /// Removes `name` from the objects listed under `keys` and from their nested `content` lists.
    /// Tool inputs and schemas are left alone, because there the name is the user's own data.
    mutating func remove(_ name: String, fromItemsIn keys: Set<String>) {
        var doomed: [Range<Int>] = []
        func visitItems(at start: Int) {
            guard data[start] == UInt8(ascii: "[") else { return }
            var cursor = start + 1
            while let item = Self.nonSpace(data, from: cursor), data[item] != UInt8(ascii: "]") {
                if data[item] == UInt8(ascii: ",") { cursor = item + 1; continue }
                guard let end = Self.skipValue(data, from: item) else { return }
                if data[item] == UInt8(ascii: "{"), let members = Self.members(of: data, objectAt: item) {
                    for (index, member) in members.enumerated() {
                        if member.key == name {
                            // Take the comma on one side with it.
                            if index + 1 < members.count {
                                doomed.append(member.range.lowerBound..<members[index + 1].range.lowerBound)
                            } else {
                                // Members removed just before this one already took their own comma.
                                let kept = members[..<index].last { $0.key != name }
                                doomed.append((kept?.range.upperBound ?? member.range.lowerBound)..<member.range.upperBound)
                            }
                        } else if member.key == "content" {
                            visitItems(at: member.value.lowerBound)
                        }
                    }
                }
                cursor = end
            }
        }
        for member in members where keys.contains(member.key) { visitItems(at: member.value.lowerBound) }
        for range in doomed.sorted(by: { $0.lowerBound > $1.lowerBound }) { data.removeSubrange(range) }
    }

    // MARK: - Scanning

    private static func nonSpace(_ data: Data, from start: Int) -> Int? {
        data.withUnsafeBytes { bytes in
            var index = start
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                default: return index
                }
            }
            return nil
        }
    }

    private static func skipString(_ bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        var index = start + 1
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "\""): return index + 1
            default: index += 1
            }
        }
        return nil
    }

    /// The offset just past the value that starts at `start`.
    private static func skipValue(_ data: Data, from start: Int) -> Int? {
        data.withUnsafeBytes { bytes in
            guard start < bytes.count else { return nil }
            switch bytes[start] {
            case UInt8(ascii: "\""):
                return skipString(bytes, from: start)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var depth = 0
                var index = start
                while index < bytes.count {
                    switch bytes[index] {
                    case UInt8(ascii: "\""):
                        guard let end = skipString(bytes, from: index) else { return nil }
                        index = end
                        continue
                    case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                    case UInt8(ascii: "}"), UInt8(ascii: "]"):
                        depth -= 1
                        if depth == 0 { return index + 1 }
                    default: break
                    }
                    index += 1
                }
                return nil
            default:
                var index = start
                while index < bytes.count, !",}] \t\r\n".utf8.contains(bytes[index]) { index += 1 }
                return index > start ? index : nil
            }
        }
    }

    private static func members(of data: Data, objectAt start: Int) -> [Member]? {
        var result: [Member] = []
        var cursor = start + 1
        while let keyStart = nonSpace(data, from: cursor) {
            if data[keyStart] == UInt8(ascii: "}") { return result }
            if data[keyStart] == UInt8(ascii: ","), !result.isEmpty { cursor = keyStart + 1; continue }
            guard data[keyStart] == UInt8(ascii: "\""),
                  let keyEnd = skipValue(data, from: keyStart),
                  let colon = nonSpace(data, from: keyEnd), data[colon] == UInt8(ascii: ":"),
                  let valueStart = nonSpace(data, from: colon + 1),
                  let valueEnd = skipValue(data, from: valueStart) else { return nil }
            result.append(Member(
                key: String(decoding: data[(keyStart + 1)..<(keyEnd - 1)], as: UTF8.self),
                range: keyStart..<valueEnd, value: valueStart..<valueEnd
            ))
            cursor = valueEnd
        }
        return nil
    }
}
