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

// Keep the last scoped comparison and bounded daily totals in the same transaction
// as the index. Historical reads never walk the filesystem or clone the node table.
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
        CREATE TABLE IF NOT EXISTS map_history(day INTEGER NOT NULL, path TEXT NOT NULL, bytes INTEGER NOT NULL, PRIMARY KEY(day,path));
        CREATE INDEX IF NOT EXISTS map_history_path_day ON map_history(path,day);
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
        let current = try Self.items(db, scope, id)
        try saveDay(store, current: current, now: now)
        guard hadBaseline else { return }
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

    private func saveDay(_ store: DiskIndex, current: [String: Item], now: Date) throws {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: now)
        let stamp = Int64(day.timeIntervalSince1970)
        if let cutoff = calendar.date(byAdding: .day, value: -399, to: day) {
            let prune = try Statement(db, "DELETE FROM map_history WHERE day < ?")
            prune.bind(1, Int64(cutoff.timeIntervalSince1970)); try prune.run()
        }
        let save = try Statement(db, """
            INSERT INTO map_history(day,path,bytes) VALUES(?,?,?)
            ON CONFLICT(day,path) DO UPDATE SET bytes=excluded.bytes
            """)
        func record(_ path: String, _ bytes: Int64) throws {
            save.bind(1, stamp); try save.bind(2, path); save.bind(3, bytes); try save.run()
        }
        if scope == root {
            // A new full observation replaces today's partial samples, including stale names.
            let clear = try Statement(db, "DELETE FROM map_history WHERE day=?")
            clear.bind(1, stamp); try clear.run()
            try record(root, current[root]?.bytes ?? 0)
            let children = current.filter { $0.key != root && $0.value.folder }.sorted {
                $0.value.bytes == $1.value.bytes ? $0.key < $1.key : $0.value.bytes > $1.value.bytes
            }
            for (path, item) in children.prefix(100) { try record(path, item.bytes) }
            // Retain observed removals when there is room. Absence from the top 100
            // alone is never taken to mean that a folder has disappeared.
            if children.count < 100 {
                let removed = previous.filter { $0.value.folder && current[$0.key] == nil }
                for path in removed.keys.sorted().prefix(100 - children.count) { try record(path, 0) }
            }
            return
        }

        // Read the actual totals after hard-link reconciliation. A one-file refresh
        // must not scan all the siblings or manufacture measurements for other folders.
        let total = try Statement(db, "SELECT bytes FROM node WHERE id=1")
        guard try total.next() else { throw IndexUnavailable() }
        try record(root, total.int(0))
        guard let name = scope.dropFirst(root.count).split(separator: "/").first else { return }
        let top = joinPath(root, String(name))
        let capacity = try Statement(db, """
            SELECT count(*), count(CASE WHEN path=? THEN 1 END) FROM map_history WHERE day=?
            """)
        try capacity.bind(1, top); capacity.bind(2, stamp)
        guard try capacity.next(), capacity.int(0) < 101 || capacity.int(1) > 0 else { return }
        if let id = try store.node(top, in: db) {
            let row = try Statement(db, "SELECT bytes,kind FROM node WHERE id=?")
            row.bind(1, id)
            if try row.next(), row.int(1) == Int64(kindDir) { try record(top, row.int(0)) }
        } else if previous[top]?.folder == true {
            try record(top, 0)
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
    var history: [HistoryPoint] = []
    var historyChanges: [HistoryComparison] = []

    init(_ db: Database, path: String, legacyErrors: Int) throws {
        unknownErrors = legacyErrors
        guard try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='map_info'").next() else { return }
        let info = try Statement(db, "SELECT path,scope,compared,unknown_errors FROM map_info")
        guard try info.next() else { return }
        let root = info.text(0)
        scope = info.text(1); compared = info.int(2) != 0; unknownErrors = Int(info.int(3))
        if try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='map_history'").next() {
            let points = try Statement(db, "SELECT day,bytes FROM map_history WHERE path=? ORDER BY day DESC LIMIT 31")
            try points.bind(1, path)
            while try points.next() { history.append(HistoryPoint(day: Date(timeIntervalSince1970: Double(points.int(0))), bytes: points.int(1))) }
            history.reverse()
            if path == root {
                let calendar = Calendar.current
                let today = calendar.startOfDay(for: Date())
                let compare = try Statement(db, """
                    SELECT old.path, current.bytes-old.bytes FROM map_history old
                    JOIN map_history current ON current.path=old.path AND current.day=?
                    WHERE old.day=? AND current.bytes!=old.bytes
                    ORDER BY abs(current.bytes-old.bytes) DESC, old.path
                    """)
                for days in [1, 7, 30] {
                    guard let prior = calendar.date(byAdding: .day, value: -days, to: today) else { continue }
                    compare.reset()
                    compare.bind(1, Int64(today.timeIntervalSince1970))
                    compare.bind(2, Int64(prior.timeIntervalSince1970))
                    while try compare.next() {
                        historyChanges.append(HistoryComparison(path: compare.text(0), days: days, delta: compare.int(1)))
                    }
                }
            }
        }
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

struct HistoryPoint: Identifiable {
    let day: Date
    let bytes: Int64
    var id: Int64 { Int64(day.timeIntervalSince1970) }
}

struct HistoryComparison: Identifiable {
    let path: String
    let days: Int
    let delta: Int64
    var id: String { "\(days):\(path)" }
}
