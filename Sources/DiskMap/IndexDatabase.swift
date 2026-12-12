import Foundation
import SQLite3

struct IndexError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class Database {
    let handle: OpaquePointer
    init(_ url: URL, write: Bool) throws {
        var connection: OpaquePointer?
        let flags = write ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY
        let status = sqlite3_open_v2(url.path, &connection, flags, nil)
        guard status == SQLITE_OK, let connection else {
            let message = connection.map { String(cString: sqlite3_errmsg($0)) } ?? url.lastPathComponent
            sqlite3_close(connection)
            throw IndexError(message)
        }
        handle = connection
        sqlite3_busy_timeout(handle, 5000)
    }
    deinit { sqlite3_close(handle) }
    var error: IndexError { IndexError(String(cString: sqlite3_errmsg(handle))) }
    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }
    func transaction<T>(write: Bool, _ work: () throws -> T) throws -> T {
        try exec(write ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let value = try work()
            try exec("COMMIT")
            return value
        } catch { try? exec("ROLLBACK"); throw error }
    }
}

final class Statement {
    let db: Database
    let handle: OpaquePointer
    init(_ db: Database, _ sql: String) throws {
        self.db = db
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db.handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw db.error }
        handle = statement
    }
    deinit { sqlite3_finalize(handle) }
    func reset() { sqlite3_reset(handle) }
    func bind(_ index: Int32, _ value: Int64) { sqlite3_bind_int64(handle, index, value) }
    func bind(_ index: Int32, _ value: String) throws {
        let status = sqlite3_bind_text(handle, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard status == SQLITE_OK else { throw db.error }
    }
    func next() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw db.error
        }
    }
    func run() throws { defer { reset() }; _ = try next() }
    func int(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }
    func text(_ column: Int32) -> String { String(cString: sqlite3_column_text(handle, column)) }
}

// Also interrupt long SQL operations such as index creation and subtree replacement.
final class DatabaseCancellation {
    let db: Database
    let cancelled: () -> Bool
    init(_ db: Database, _ cancelled: @escaping () -> Bool) {
        self.db = db; self.cancelled = cancelled
        sqlite3_progress_handler(db.handle, 16384, { context in
            guard let context else { return 0 }
            return Unmanaged<DatabaseCancellation>.fromOpaque(context).takeUnretainedValue().cancelled() ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    func stop() { sqlite3_progress_handler(db.handle, 0, nil, nil) }
}
