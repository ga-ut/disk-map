import CDuckDB
import Foundation

enum Val {
    case s(String), i(Int64), d(Double), null

    var str: String { if case let .s(v) = self { return v }; if case let .i(v) = self { return String(v) }; return "" }
    var int: Int64 { if case let .i(v) = self { return v }; if case let .d(v) = self { return Int64(v) }; return 0 }
    var isNull: Bool { if case .null = self { return true }; return false }
}

/// Thin wrapper over the DuckDB C API: in-memory database, per-process temp dir, chunked result reading.
final class DB {
    private var db: duckdb_database?
    private(set) var con: duckdb_connection?
    let tmpDir: String

    init(memoryLimit: String = "3GB") throws {
        tmpDir = cacheDir + "/duckdb-tmp-\(getpid())"  // per process: several agents may query at once
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        guard duckdb_open(nil, &db) == DuckDBSuccess, duckdb_connect(db, &con) == DuckDBSuccess else {
            throw FsqError("could not open DuckDB")
        }
        try exec("""
            SET temp_directory=\(sqlLit(tmpDir)); SET max_temp_directory_size='3GB';
            SET memory_limit=\(sqlLit(memoryLimit)); SET preserve_insertion_order=false;
            """)
    }

    deinit {
        duckdb_disconnect(&con)
        duckdb_close(&db)
        try? FileManager.default.removeItem(atPath: tmpDir)
    }

    func exec(_ sql: String) throws {
        var res = duckdb_result()
        defer { duckdb_destroy_result(&res) }
        if duckdb_query(con, sql, &res) == DuckDBError {
            throw FsqError(String(cString: duckdb_result_error(&res)))
        }
    }

    /// Streams result rows chunk by chunk (no full materialization).
    func each(_ sql: String, _ body: ([Val]) throws -> Void) throws {
        var res = duckdb_result()
        defer { duckdb_destroy_result(&res) }
        if duckdb_query(con, sql, &res) == DuckDBError {
            throw FsqError(String(cString: duckdb_result_error(&res)))
        }
        let ncol = Int(duckdb_column_count(&res))
        let types = (0 ..< ncol).map { duckdb_column_type(&res, idx_t($0)) }
        while let fetched = duckdb_fetch_chunk(res) {
            var chunk: duckdb_data_chunk? = fetched
            defer { duckdb_destroy_data_chunk(&chunk) }
            let n = Int(duckdb_data_chunk_get_size(chunk))
            var data: [UnsafeMutableRawPointer?] = []
            var valid: [UnsafeMutablePointer<UInt64>?] = []
            for c in 0 ..< ncol {
                let v = duckdb_data_chunk_get_vector(chunk, idx_t(c))
                data.append(duckdb_vector_get_data(v))
                valid.append(duckdb_vector_get_validity(v))
            }
            var row = [Val](repeating: .null, count: ncol)
            for r in 0 ..< n {
                for c in 0 ..< ncol {
                    if let m = valid[c], !duckdb_validity_row_is_valid(m, idx_t(r)) { row[c] = .null; continue }
                    guard let p = data[c] else { row[c] = .null; continue }
                    switch types[c] {
                    case DUCKDB_TYPE_VARCHAR:
                        var s = p.assumingMemoryBound(to: duckdb_string_t.self)[r]
                        let len = Int(duckdb_string_t_length(s))
                        let ptr = duckdb_string_t_data(&s)!
                        row[c] = .s(String(decoding: UnsafeRawBufferPointer(start: ptr, count: len), as: UTF8.self))
                    case DUCKDB_TYPE_BIGINT, DUCKDB_TYPE_TIMESTAMP, DUCKDB_TYPE_TIMESTAMP_TZ:
                        row[c] = .i(p.assumingMemoryBound(to: Int64.self)[r])
                    case DUCKDB_TYPE_INTEGER:
                        row[c] = .i(Int64(p.assumingMemoryBound(to: Int32.self)[r]))
                    case DUCKDB_TYPE_UBIGINT:
                        row[c] = .i(Int64(truncatingIfNeeded: p.assumingMemoryBound(to: UInt64.self)[r]))
                    case DUCKDB_TYPE_HUGEINT:
                        row[c] = .i(Int64(truncatingIfNeeded: p.assumingMemoryBound(to: duckdb_hugeint.self)[r].lower))
                    case DUCKDB_TYPE_DOUBLE:
                        row[c] = .d(p.assumingMemoryBound(to: Double.self)[r])
                    case DUCKDB_TYPE_BOOLEAN:
                        row[c] = .i(p.assumingMemoryBound(to: Bool.self)[r] ? 1 : 0)
                    default:
                        throw FsqError("internal: unsupported DuckDB column type \(types[c].rawValue)")
                    }
                }
                try body(row)
            }
        }
    }

    func rows(_ sql: String) throws -> [[Val]] {
        var out: [[Val]] = []
        try each(sql) { out.append($0) }
        return out
    }

    func appender(_ table: String) throws -> Appender { try Appender(con, table) }
}

final class Appender {
    private var a: duckdb_appender?

    init(_ con: duckdb_connection?, _ table: String) throws {
        guard duckdb_appender_create(con, nil, table, &a) == DuckDBSuccess else { throw FsqError("appender: \(table)") }
    }

    deinit { duckdb_appender_destroy(&a) }

    @inline(__always) func s(_ v: String) {
        var v = v
        v.withUTF8 { b in
            if let base = b.baseAddress {
                _ = base.withMemoryRebound(to: CChar.self, capacity: b.count) { duckdb_append_varchar_length(a, $0, idx_t(b.count)) }
            } else {
                _ = duckdb_append_varchar(a, "")
            }
        }
    }

    @inline(__always) func i(_ v: Int64) { _ = duckdb_append_int64(a, v) }
    @inline(__always) func null() { _ = duckdb_append_null(a) }

    @inline(__always) func endRow() throws {
        if duckdb_appender_end_row(a) == DuckDBError { throw FsqError("append: \(errorText())") }
    }

    func close() throws {
        if duckdb_appender_close(a) == DuckDBError { throw FsqError("append close: \(errorText())") }
    }

    private func errorText() -> String {
        var e = duckdb_appender_error_data(a)
        defer { duckdb_destroy_error_data(&e) }
        return duckdb_error_data_message(e).map { String(cString: $0) } ?? "unknown"
    }
}
