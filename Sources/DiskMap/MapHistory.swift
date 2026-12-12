import Foundation
import FSQScan

struct SizeChange: Identifiable {
    let path: String
    let before: Int64
    let after: Int64
    let removed: Bool
    let folder: Bool
    var delta: Int64 { after - before }
    var id: String { path }
}

// Keep one comparison, scoped timestamps and sparse read errors. Never copy the
// whole index just to compare two snapshots. All changes share the node transaction.
struct MapHistory {
    let root: String
    let scope: String
    private let db: Database
    private let previous: [String: Item]
    private let hadBaseline: Bool
    private let unknownErrors: Int64
    private struct Item {
        let bytes: Int64
        let folder: Bool
    }

    init(_ db: Database, store: DiskIndex, scope: String, old: Int64?) throws {
        self.db = db
        root = store.root
        self.scope = scope
        try db.exec("""
        CREATE TABLE IF NOT EXISTS map_info(path TEXT PRIMARY KEY, scope TEXT, compared INTEGER, unknown_errors INTEGER);
        CREATE TABLE IF NOT EXISTS checked(path TEXT PRIMARY KEY, ms INTEGER);
        CREATE TABLE IF NOT EXISTS read_errors(path TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS changes(path TEXT PRIMARY KEY, before INTEGER, after INTEGER, removed INTEGER, folder INTEGER);
        """)
        let status = try Statement(db, """
            SELECT COALESCE((SELECT unknown_errors FROM map_info LIMIT 1),errors) FROM state
            WHERE EXISTS(SELECT 1 FROM node WHERE id=1 AND parent=0)
            """)
        hadBaseline = try status.next()
        unknownErrors = hadBaseline && scope != store.root ? status.int(0) : 0
        previous = hadBaseline ? try Self.items(db, scope, old) : [:]
    }

    // Compare the scanned item and immediate folders. An individual file refresh
    // stays O(path depth), even in directories that contain millions of siblings.
    private static func items(_ db: Database, _ scope: String, _ id: Int64?) throws -> [String: Item] {
        guard let id else { return [:] }
        let row = try Statement(db, "SELECT bytes,kind,folders FROM node WHERE id=?")
        row.bind(1, id)
        guard try row.next() else { return [:] }
        var items = [scope: Item(bytes: row.int(0), folder: row.int(1) == Int64(kindDir))]
        guard row.int(2) > 1 else { return items }
        let children = try Statement(db, "SELECT name,bytes FROM node WHERE parent=? AND kind=?")
        children.bind(1, id); children.bind(2, Int64(kindDir))
        while try children.next() {
            items[joinPath(scope, children.text(0))] = Item(bytes: children.int(1), folder: true)
        }
        return items
    }

    func finish(_ store: DiskIndex, errors: [String], now: Date = Date()) throws {
        let full = scope == root
        let id = try store.node(scope, in: db)
        if full {
            try db.exec("DELETE FROM checked; DELETE FROM read_errors; DELETE FROM state; INSERT INTO state VALUES(0,0)")
        } else {
            // Binary prefix interval avoids LIKE wildcards in real filenames.
            for table in ["checked", "read_errors"] {
                let clear = try Statement(db, "DELETE FROM \(table) WHERE path=? OR (path>=? AND path<?)")
                try clear.bind(1, scope); try clear.bind(2, scope + "/"); try clear.bind(3, scope + "0")
                try clear.run()
            }
        }
        if id != nil {
            let date = try Statement(db, "INSERT INTO checked VALUES(?,?)")
            try date.bind(1, scope); date.bind(2, Int64(now.timeIntervalSince1970 * 1000)); try date.run()
        }
        let failed = try Statement(db, "INSERT INTO read_errors VALUES(?)")
        for path in errors { try failed.bind(1, path); try failed.run() }
        let stamp = try Statement(db, "UPDATE state SET updated=?, errors=?+(SELECT count(*) FROM read_errors)")
        stamp.bind(1, Int64(now.timeIntervalSince1970)); stamp.bind(2, unknownErrors); try stamp.run()
        try db.exec("DELETE FROM map_info; DELETE FROM changes")
        let info = try Statement(db, "INSERT INTO map_info VALUES(?,?,?,?)")
        try info.bind(1, root); try info.bind(2, scope)
        info.bind(3, hadBaseline ? 1 : 0); info.bind(4, unknownErrors); try info.run()
        guard hadBaseline else { return }
        let current = try Self.items(db, scope, id)
        let change = try Statement(db, "INSERT INTO changes VALUES(?,?,?,?,?)")
        for path in Set(previous.keys).union(current.keys) {
            let before = previous[path]?.bytes ?? 0, after = current[path]?.bytes ?? 0
            guard before != after else { continue }
            try change.bind(1, path); change.bind(2, before); change.bind(3, after)
            change.bind(4, current[path] == nil ? 1 : 0)
            change.bind(5, (current[path] ?? previous[path])?.folder == true ? 1 : 0)
            try change.run()
        }
    }
}

struct MapDetails {
    var scope: String?
    var scanned: Date?
    var full: Date?
    var compared = false
    var unknownErrors = 0
    var changes: [SizeChange] = []
    var changeCount = 0

    init(_ db: Database, path: String, legacyErrors: Int) throws {
        unknownErrors = legacyErrors
        guard try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='map_info'").next() else { return }
        let info = try Statement(db, "SELECT path,scope,compared,unknown_errors FROM map_info")
        guard try info.next() else { return }
        let root = info.text(0)
        scope = info.text(1); compared = info.int(2) != 0; unknownErrors = Int(info.int(3))
        let lookup = try Statement(db, "SELECT ms FROM checked WHERE path=?")
        var cursor = path
        while DiskIndex.contained(cursor, in: root) {
            lookup.reset(); try lookup.bind(1, cursor)
            if try lookup.next() {
                let stamp = Date(timeIntervalSince1970: Double(lookup.int(0)) / 1000)
                if scanned == nil { scanned = stamp }
                if cursor == root { full = stamp }
            }
            if cursor == root || cursor == "/" { break }
            cursor = parentDir(cursor)
        }
        guard compared else { return }
        let count = try Statement(db, "SELECT count(*) FROM changes")
        if try count.next() { changeCount = Int(count.int(0)) }
        let rows = try Statement(db, """
            SELECT path,before,after,removed,folder FROM changes
            ORDER BY abs(after-before) DESC,path LIMIT 100
            """)
        while try rows.next() {
            changes.append(SizeChange(path: rows.text(0), before: rows.int(1), after: rows.int(2),
                                      removed: rows.int(3) != 0, folder: rows.int(4) != 0))
        }
    }
}
