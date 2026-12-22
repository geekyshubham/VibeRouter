import Foundation
import SQLite3

/// Read/write VS Code-style `state.vscdb` ItemTable rows (Cursor, Copilot, Antigravity, Kiro).
enum VscdbStore {
    static func readString(dbURL: URL, key: String) -> String? {
        let path = dbURL.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2_000)

        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if let cstr = sqlite3_column_text(stmt, 0) {
            let value = String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let bytes = sqlite3_column_bytes(stmt, 0)
        if bytes > 0, let blob = sqlite3_column_blob(stmt, 0) {
            let data = Data(bytes: blob, count: Int(bytes))
            let value = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (value?.isEmpty == false) ? value : nil
        }
        return nil
    }

    static func writeString(dbURL: URL, key: String, value: String) throws {
        try writeStrings(dbURL: dbURL, [key: value])
    }

    /// All rows or none: half a login is another account's token under this account's name. Nil deletes a row.
    static func writeStrings(dbURL: URL, _ values: [String: String?]) throws {
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let path = dbURL.path
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw VscdbError.openFailed(path)
        }
        defer { sqlite3_close(db) }
        // The app may be saving something of its own.
        sqlite3_busy_timeout(db, 5_000)
        func run(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw VscdbError.writeFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try run("BEGIN IMMEDIATE")
        do {
            // The app creates the table on its first launch.
            try run("CREATE TABLE IF NOT EXISTS ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)")
            for (key, value) in values {
                var stmt: OpaquePointer?
                let sql = value == nil ? "DELETE FROM ItemTable WHERE key = ?"
                    : "INSERT INTO ItemTable (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw VscdbError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, key, -1, transient)
                if let value {
                    let data = Data(value.utf8)
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(data.count), transient) }
                }
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw VscdbError.writeFailed(String(cString: sqlite3_errmsg(db))) }
            }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    enum VscdbError: LocalizedError {
        case openFailed(String)
        case prepareFailed
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .openFailed(let path): return "Could not open state database at \(path)"
            case .prepareFailed: return "Could not prepare state database write"
            case .writeFailed(let msg): return "State database write failed: \(msg)"
            }
        }
    }
}
