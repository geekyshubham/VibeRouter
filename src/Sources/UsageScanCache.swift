import Foundation
import SQLite3

/// One billed pass of one request. Counts only: prices are applied when rows are added up, so a
/// new price list never needs the logs again.
struct UsageLogRow: Equatable {
    /// Identity of the request, so copies in resumed, forked or moved files count once.
    var key: UInt64
    /// Unix seconds, so a timezone change never needs the logs again either.
    var time: UInt32
    /// Uncached input.
    var input: UInt32
    var output: UInt32
    var cacheRead: UInt32
    var cacheWrite5m: UInt32
    var cacheWrite1h: UInt32
    /// As declared by the tool; can differ from the sum of the parts.
    var total: UInt32
    var webSearches: UInt16
    /// Index into the file's `models`.
    var model: UInt16
    var origin: UInt8
    var billing: UInt8
    /// 0 for the extra passes of one request.
    var requests: UInt8

    var promptTokens: Int { Int(input) + Int(cacheRead) + Int(cacheWrite5m) + Int(cacheWrite1h) }
}

/// What one log file contributed.
struct UsageLogFile {
    /// Parser state carried across lines, and across incremental resumes of the same file.
    struct ParseState: Codable {
        var currentModel: String
        // Codex re-emits `token_count` events on rate-limit refreshes with an identical
        // `last_token_usage` while `total_token_usage` is unchanged; skip those.
        var codexPrevCumulative = -1
        var codexSawSessionMeta = false
        var codexHistoryStartOrdinal: Int?
        var codexUsesRecords = false
        var codexSkipForkReplay = false
        var codexForkCreatedAtMs: Int64?
        var codexForkReplayDeadline: Date?
        var codexServiceTier: String?
    }

    /// Everything but the rows.
    struct Details: Codable {
        var parsedOffset = 0
        var tailFingerprint = Data()
        var state: ParseState
        var models: [String] = []
        /// Claude-logged Kiro proxy requests keyed by message id.
        var kiroEntries: [String: KiroProxyUsageLedger.Entry] = [:]
    }

    let providerID: String
    var mtime: Date
    var size: Int
    var details: Details
    var rows: [UsageLogRow] = []
}

/// Parsed log files, kept between launches so a start does not re-read months of transcripts.
/// Holds token counts and model names, never text from a conversation. A lost or unreadable file
/// only costs one full read.
final class UsageScanCache {
    static let shared = UsageScanCache(url: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("VibeRouter", isDirectory: true)
        .appendingPathComponent("usage-scan.sqlite"))

    /// Bump the first factor when the meaning of a stored field changes.
    private static let schemaVersion = Int32(1 * 1000 + MemoryLayout<UsageLogRow>.stride)

    private let url: URL?
    private let lock = NSLock()
    private var files: [String: UsageLogFile] = [:]
    private var unsaved = Set<String>()
    private var isLoaded: Bool

    /// Memory only without a `url`.
    init(url: URL?) {
        self.url = url
        isLoaded = url == nil
    }

    func file(atPath path: String) -> UsageLogFile? {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return files[path]
    }

    func set(_ file: UsageLogFile, forPath path: String) {
        lock.lock(); defer { lock.unlock() }
        files[path] = file
        unsaved.insert(path)
    }

    /// Writes only the files that changed, and forgets those under `roots` that a scan no longer found.
    func save(keeping live: Set<String>, under roots: [String]) {
        lock.lock(); defer { lock.unlock() }
        let gone = files.keys.filter { path in
            !live.contains(path) && roots.contains { path.hasPrefix($0 + "/") }
        }
        for path in gone { files[path] = nil }
        let changed = unsaved.compactMap { path in files[path].map { (path, $0) } }
        unsaved = []
        guard url != nil, !gone.isEmpty || !changed.isEmpty, let db = open() else { return }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        for path in gone {
            Self.run(db, "DELETE FROM files WHERE path = ?1") { Self.bind(path, 1, $0) }
        }
        for (path, file) in changed {
            guard let details = try? JSONEncoder().encode(file.details) else { continue }
            let rows = Self.pack(file.rows)
            Self.run(db, "INSERT OR REPLACE INTO files VALUES (?1, ?2, ?3, ?4, ?5, ?6)") { stmt in
                Self.bind(path, 1, stmt)
                Self.bind(file.providerID, 2, stmt)
                sqlite3_bind_double(stmt, 3, file.mtime.timeIntervalSinceReferenceDate)
                sqlite3_bind_int64(stmt, 4, Int64(file.size))
                Self.bind(details, 5, stmt)
                Self.bind(rows, 6, stmt)
            }
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        files = [:]
        unsaved = []
    }

    // MARK: - Storage

    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let db = open() else { return }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT path, provider, mtime, size, details, rows FROM files", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = sqlite3_column_text(stmt, 0), let provider = sqlite3_column_text(stmt, 1),
                  let details = try? decoder.decode(UsageLogFile.Details.self, from: Self.data(stmt, 4)),
                  let rows = Self.unpack(Self.data(stmt, 5))
            else { continue }
            files[String(cString: path)] = UsageLogFile(
                providerID: String(cString: provider),
                mtime: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2)),
                size: Int(sqlite3_column_int64(stmt, 3)),
                details: details,
                rows: rows
            )
        }
    }

    private func open() -> OpaquePointer? {
        guard let url else { return nil }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let (db, error) = Self.openDatabase(at: url)
        guard error == SQLITE_NOTADB || error == SQLITE_CORRUPT else { return db }
        // Damaged: start again, it is only a cache.
        try? FileManager.default.removeItem(at: url)
        return Self.openDatabase(at: url).db
    }

    private static func openDatabase(at url: URL) -> (db: OpaquePointer?, error: Int32) {
        var db: OpaquePointer?
        func failed() -> (OpaquePointer?, Int32) {
            let error = sqlite3_errcode(db)
            sqlite3_close(db)
            return (nil, error)
        }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return failed() }
        sqlite3_busy_timeout(db, 2000)
        chmod(url.path, 0o600)
        var version: Int32 = -1
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int(stmt, 0)
        }
        sqlite3_finalize(stmt)
        if version == schemaVersion { return (db, SQLITE_OK) }
        let setUp = """
        DROP TABLE IF EXISTS files;
        CREATE TABLE files (path TEXT PRIMARY KEY, provider TEXT, mtime REAL, size INTEGER, details BLOB, rows BLOB);
        PRAGMA user_version = \(schemaVersion);
        """
        guard version >= 0, sqlite3_exec(db, setUp, nil, nil, nil) == SQLITE_OK else { return failed() }
        return (db, SQLITE_OK)
    }

    private static func run(_ db: OpaquePointer?, _ sql: String, _ bind: (OpaquePointer?) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bind(stmt)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func bind(_ text: String, _ index: Int32, _ stmt: OpaquePointer?) {
        sqlite3_bind_text(stmt, index, text, -1, transient)
    }

    private static func bind(_ data: Data, _ index: Int32, _ stmt: OpaquePointer?) {
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient) }
    }

    private static func data(_ stmt: OpaquePointer?, _ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    private static func pack(_ rows: [UsageLogRow]) -> Data {
        guard !rows.isEmpty else { return Data() }
        let raw = rows.withUnsafeBytes { NSData(bytes: $0.baseAddress, length: $0.count) }
        return ((try? raw.compressed(using: .lz4)) ?? NSData()) as Data
    }

    private static func unpack(_ packed: Data) -> [UsageLogRow]? {
        guard !packed.isEmpty else { return [] }
        guard let raw = try? (packed as NSData).decompressed(using: .lz4),
              raw.length % MemoryLayout<UsageLogRow>.stride == 0
        else { return nil }
        return [UsageLogRow](unsafeUninitializedCapacity: raw.length / MemoryLayout<UsageLogRow>.stride) { buffer, count in
            raw.getBytes(UnsafeMutableRawPointer(buffer.baseAddress!), length: raw.length)
            count = raw.length / MemoryLayout<UsageLogRow>.stride
        }
    }
}
