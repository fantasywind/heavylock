// stats.db opened for reading only: nothing is created or upgraded, and a failed statement is an error rather than
// an empty result.
// SPDX-License-Identifier: MIT
import Foundation
import SQLite3

final class ReadDB {
    private final class Memo { var texts: [[String: String]] = [[:], [:]] }
    private let shown = Memo()
    private var h: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else { throw QueryError.noData }
        try open(path, SQLITE_OPEN_READONLY)
        // A read-only connection cannot create the -wal and -shm files of a database that has none, as a copy or a
        // database closed by its last writer. One that may write can; query_only still keeps it from changing data.
        if sqlite3_exec(h, "SELECT 1 FROM meta LIMIT 0", nil, nil, nil) & 0xff == SQLITE_CANTOPEN {
            sqlite3_close(h)
            try open(path, SQLITE_OPEN_READWRITE)
        }
        sqlite3_busy_timeout(h, 500)
        // redacted(text, cut): the text as it is shown, so a filter cannot tell what is hidden
        sqlite3_create_function(h, "redacted", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, Unmanaged.passUnretained(shown).toOpaque(), { context, _, values in
            guard let values, let bytes = sqlite3_value_text(values[0]) else { return sqlite3_result_null(context) }
            let text = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(values[0]))), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
            let cut = sqlite3_value_int(values[1]) != 0
            // the same commands come back again and again, and the matches are counted and listed separately
            let memo = Unmanaged<Memo>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()
            let shown = memo.texts[cut ? 1 : 0][text] ?? Redactor.redact(text, cut: cut).text
            memo.texts[cut ? 1 : 0][text] = shown
            sqlite3_result_text(context, shown, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }, nil, nil)
        _ = try rows("PRAGMA query_only=1")
        let version = try rows("SELECT v FROM meta WHERE k='schema'").first?.first as? String
        guard (version.flatMap { Int($0) } ?? 0) >= JobStore.schema else { throw QueryError.outdatedDatabase }
    }

    deinit { sqlite3_close(h) }

    private func open(_ path: String, _ flags: Int32) throws {
        let code = sqlite3_open_v2(path, &h, flags, nil)
        guard code == SQLITE_OK else { throw Self.error(code) }
    }

    private static func error(_ code: Int32) -> QueryError {
        code & 0xff == SQLITE_BUSY || code & 0xff == SQLITE_LOCKED ? .busy : .unreadable
    }

    /// numeric columns as Double, text as String, NULL as nil
    func rows(_ sql: String, _ args: [Any?] = []) throws -> [[Any?]] {
        var st: OpaquePointer?
        var code = sqlite3_prepare_v2(h, sql, -1, &st, nil)
        guard code == SQLITE_OK else { throw Self.error(code) }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as String: sqlite3_bind_text(st, idx, v, -1, Self.transient)
            default: sqlite3_bind_null(st, idx)
            }
        }
        var out: [[Any?]] = []
        let columns = sqlite3_column_count(st)
        while true {
            code = sqlite3_step(st)
            if code == SQLITE_DONE { return out }
            guard code == SQLITE_ROW else { throw Self.error(code) }
            out.append((0..<columns).map { c -> Any? in
                switch sqlite3_column_type(st, c) {
                case SQLITE_INTEGER, SQLITE_FLOAT: return sqlite3_column_double(st, c)
                case SQLITE_TEXT: return String(decoding: UnsafeBufferPointer(start: sqlite3_column_text(st, c), count: Int(sqlite3_column_bytes(st, c))), as: UTF8.self)
                default: return nil
                }
            })
        }
    }
}
