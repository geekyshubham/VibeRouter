import Foundation
import Security

/// The `agy` CLI's saved OAuth login: macOS Keychain first (go-keyring), token file as fallback.
/// Updates are in place, keeping every unrelated field and the stored encoding.
enum AntigravityCLIToken {
    static let keychainService = "gemini"
    static let keychainAccount = "antigravity"
    private static let keyringBase64Prefix = "go-keyring-base64:"
    private static let keyringHexPrefix = "go-keyring-encoded:"

    enum WriteResult: Equatable {
        case notSignedIn
        case updated
        case unrecognized
        case writeFailed
    }

    struct Snapshot: Equatable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiry: Date?
        /// The account agy reports itself signed in as (`id_token_email`), which it trusts without checking the token.
        var email: String? = nil
    }

    static var tokenFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
    }

    // MARK: - Live store

    /// The login `agy` will use next, read in the same precedence `agy` applies.
    static func currentSnapshot() -> Snapshot? {
        if let stored = readKeychain().value {
            return snapshot(ofKeyringValue: stored)
        }
        guard let data = try? Data(contentsOf: tokenFileURL) else { return nil }
        return snapshot(of: data)
    }

    /// Write a token into both `agy` stores. The Keychain result wins because `agy` reads it first.
    static func apply(
        accessToken: String,
        refreshToken: String?,
        idToken: String?,
        email: String?,
        expiry: Date
    ) -> WriteResult {
        var keychainResult = WriteResult.notSignedIn
        let keychain = readKeychain(waitingUpTo: 5, fresh: true)
        if keychain.value == nil, keychain.status != errSecSuccess, keychain.status != errSecItemNotFound {
            // An item exists that could not be read. agy keeps signing in with it,
            // so updating only the token file would leave agy on the old account.
            keychainResult = .writeFailed
        }
        if let stored = keychain.value {
            if let updated = updateKeyringValue(
                stored,
                accessToken: accessToken,
                refreshToken: refreshToken,
                idToken: idToken,
                email: email,
                expiry: expiry
            ) {
                keychainResult = writeKeychain(updated) ? .updated : .writeFailed
            } else {
                keychainResult = .unrecognized
            }
        }

        var fileResult = WriteResult.notSignedIn
        let url = tokenFileURL
        if let existing = try? Data(contentsOf: url) {
            if let updated = update(
                existing,
                accessToken: accessToken,
                refreshToken: refreshToken,
                idToken: idToken,
                email: email,
                expiry: expiry
            ) {
                fileResult = writeFile(updated, to: url) ? .updated : .writeFailed
            } else {
                fileResult = .unrecognized
            }
        }

        return keychainResult == .notSignedIn ? fileResult : keychainResult
    }

    private static func readKeychain(waitingUpTo wait: TimeInterval = 0.5,
                                     fresh: Bool = false) -> (value: String?, status: OSStatus) {
        let result = NativeKeychain.read(service: keychainService, account: keychainAccount,
                                         waitingUpTo: wait, fresh: fresh)
        guard let data = result.data,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return (nil, result.status) }
        return (value, result.status)
    }

    private static func writeKeychain(_ value: String) -> Bool {
        NativeKeychain.write(Data(value.utf8), service: keychainService, account: keychainAccount)
    }

    /// Back up the original once, write atomically, and keep both owner-only.
    private static func writeFile(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        let backup = url.appendingPathExtension("viberouter-bak")
        if fm.fileExists(atPath: url.path), !fm.fileExists(atPath: backup.path) {
            try? fm.copyItem(at: url, to: backup)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return false
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    // MARK: - Parsing

    static func snapshot(ofKeyringValue stored: String) -> Snapshot? {
        guard let (_, payload) = decodeKeyringValue(stored) else { return nil }
        return snapshot(of: payload)
    }

    static func snapshot(of data: Data) -> Snapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = tokenObject(in: root),
              let accessKey = accessTokenKeys.first(where: { token[$0] is String }),
              let access = token[accessKey] as? String
        else { return nil }
        let refresh = refreshTokenKeys.lazy.compactMap { token[$0] as? String }.first
        let idToken = idTokenKeys.lazy.compactMap { token[$0] as? String }.first
        let expiry = expiryKeys.lazy.compactMap { parseExpiry(token[$0]) }.first
        return Snapshot(accessToken: access, refreshToken: refresh, idToken: idToken, expiry: expiry,
                        email: storedEmail(in: root))
    }

    /// The first identity email in the stored login, `id_token_email` (agy's own field) first.
    private static func storedEmail(in object: [String: Any]) -> String? {
        for key in identityEmailKeys {
            if let value = object[key] as? String, !value.isEmpty { return value }
        }
        for value in object.values {
            if let child = value as? [String: Any], let found = storedEmail(in: child) { return found }
        }
        return nil
    }

    private static func tokenObject(in object: [String: Any]) -> [String: Any]? {
        if accessTokenKeys.contains(where: { object[$0] is String }) { return object }
        for value in object.values {
            if let child = value as? [String: Any], let found = tokenObject(in: child) { return found }
        }
        return nil
    }

    private static func parseExpiry(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let raw = number.doubleValue
            guard raw > 0 else { return nil }
            return Date(timeIntervalSince1970: raw > 100_000_000_000 ? raw / 1000 : raw)
        }
        guard let string = value as? String else { return nil }
        let withoutFraction = string.replacingOccurrences(
            of: #"\.\d+"#,
            with: "",
            options: .regularExpression
        )
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: withoutFraction)
    }

    // MARK: - Updating

    /// Update a go-keyring stored value, re-encoding it with the same scheme it was read with.
    static func updateKeyringValue(
        _ stored: String,
        accessToken: String,
        refreshToken: String?,
        idToken: String?,
        email: String?,
        expiry: Date
    ) -> String? {
        guard let (prefix, payload) = decodeKeyringValue(stored),
              let updated = update(
                  payload,
                  accessToken: accessToken,
                  refreshToken: refreshToken,
                  idToken: idToken,
                  email: email,
                  expiry: expiry
              )
        else { return nil }
        switch prefix {
        case keyringBase64Prefix: return prefix + updated.base64EncodedString()
        case keyringHexPrefix: return prefix + updated.map { String(format: "%02x", $0) }.joined()
        default: return String(decoding: updated, as: UTF8.self)
        }
    }

    private static func decodeKeyringValue(_ stored: String) -> (prefix: String, payload: Data)? {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(keyringBase64Prefix) {
            guard let data = Data(base64Encoded: String(trimmed.dropFirst(keyringBase64Prefix.count))) else { return nil }
            return (keyringBase64Prefix, data)
        }
        if trimmed.hasPrefix(keyringHexPrefix) {
            guard let data = hexDecode(String(trimmed.dropFirst(keyringHexPrefix.count))) else { return nil }
            return (keyringHexPrefix, data)
        }
        return ("", Data(trimmed.utf8))
    }

    private static func hexDecode(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count.isMultiple(of: 2) else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(decoding: chars[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }

    private static let accessTokenKeys = ["access_token", "accessToken"]
    private static let refreshTokenKeys = ["refresh_token", "refreshToken"]
    private static let idTokenKeys = ["id_token", "idToken"]
    /// agy keeps the signed-in email beside the token, not inside it: `{"id_token_email": …, "token": {…}}`.
    private static let identityEmailKeys = ["id_token_email", "email", "user_email"]
    private static let expiryKeys = ["expiry", "expiry_date", "expiresAt", "expires_at", "expiry_timestamp"]

    /// Replace token fields in the existing `agy` token JSON, keeping every other field.
    /// Returns nil when no object containing an access token is found.
    static func update(
        _ existing: Data,
        accessToken: String,
        refreshToken: String?,
        idToken: String?,
        email: String?,
        expiry: Date
    ) -> Data? {
        guard let root = try? JSONSerialization.jsonObject(with: existing) as? [String: Any],
              var updated = updateObject(
                  root,
                  accessToken: accessToken,
                  refreshToken: refreshToken,
                  idToken: idToken,
                  expiry: expiry
              )
        else { return nil }
        if let email = email?.agyNonBlank ?? idToken.flatMap(emailClaim(ofIDToken:)) {
            updated = replacingEmails(in: updated, with: email)
        }
        return try? JSONSerialization.data(withJSONObject: updated, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Rewrite every identity email in the tree. agy reads `id_token_email` at the top level
    /// and believes it over the token, so leaving it behind keeps agy on the previous account.
    private static func replacingEmails(in object: [String: Any], with email: String) -> [String: Any] {
        var out = object
        for (key, value) in object {
            if identityEmailKeys.contains(key), value is String {
                out[key] = email
            } else if let child = value as? [String: Any] {
                out[key] = replacingEmails(in: child, with: email)
            }
        }
        return out
    }

    private static func emailClaim(ofIDToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return (claims["email"] as? String)?.agyNonBlank
    }

    private static func updateObject(
        _ object: [String: Any],
        accessToken: String,
        refreshToken: String?,
        idToken: String?,
        expiry: Date
    ) -> [String: Any]? {
        guard let accessKey = accessTokenKeys.first(where: { object[$0] is String }) else {
            for (key, value) in object {
                guard let child = value as? [String: Any],
                      let updatedChild = updateObject(
                          child,
                          accessToken: accessToken,
                          refreshToken: refreshToken,
                          idToken: idToken,
                          expiry: expiry
                      )
                else { continue }
                var out = object
                out[key] = updatedChild
                return out
            }
            return nil
        }

        let camel = accessKey == "accessToken"
        var out = object
        out[accessKey] = accessToken

        if let refreshToken {
            let key = refreshTokenKeys.first(where: { object[$0] != nil }) ?? (camel ? "refreshToken" : "refresh_token")
            out[key] = refreshToken
        }

        for key in idTokenKeys where object[key] != nil {
            if let idToken { out[key] = idToken } else { out.removeValue(forKey: key) }
        }

        if let key = expiryKeys.first(where: { object[$0] != nil }) {
            out[key] = encodeExpiry(expiry, like: object[key])
        } else {
            out["expiry"] = rfc3339(expiry)
        }
        return out
    }

    /// Match the existing expiry encoding: RFC 3339 string, or epoch seconds/milliseconds.
    private static func encodeExpiry(_ expiry: Date, like existing: Any?) -> Any {
        if let number = existing as? NSNumber {
            let seconds = expiry.timeIntervalSince1970
            return number.doubleValue > 100_000_000_000 ? Int(seconds * 1000) : Int(seconds)
        }
        return rfc3339(expiry)
    }

    private static func rfc3339(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}

private extension String {
    var agyNonBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
