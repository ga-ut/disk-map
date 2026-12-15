import Foundation
import FSQScan

struct SizeChange: Identifiable {
    let path: String
    let before: Int64
    let after: Int64
    let removed: Bool
    let folder: Bool
    var reason: GrowthReason = .measured
    var regrew = false
    var delta: Int64 { after - before }
    var id: String { path }
}

// Keep the last scoped comparison and bounded daily totals in the same transaction
// as the index. Historical reads never walk the filesystem or clone the node table.
struct MapHistory {
    let root: String
    let scope: String
    // A batch compares only the moved branches. Their common parent is a
    // display label and must never be stamped as a fully refreshed subtree.
    private let branches: Set<String>
    private let db: Database
    private let previous: GrowthSample
    private let priorCoverage: GrowthCoverage
    private let priorAncestors: [String: Int64]
    let hadBaseline: Bool
    private let unknownErrors: Int64
    static let nestedLimit = 256

    init(_ db: Database, store: DiskIndex, scope: String, old: Int64?, removals: [String:Int64] = [:]) throws {
        self.db = db
        root = store.root
        self.scope = scope
        branches = removals.isEmpty ? [scope] : Set(removals.keys)
        try db.exec("""
        CREATE TABLE IF NOT EXISTS map_info(path TEXT PRIMARY KEY, scope TEXT, compared INTEGER, unknown_errors INTEGER);
        CREATE TABLE IF NOT EXISTS checked(path TEXT PRIMARY KEY, ms INTEGER);
        CREATE TABLE IF NOT EXISTS read_errors(path TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS read_errors_path ON read_errors(path);
        CREATE TABLE IF NOT EXISTS changes(path TEXT PRIMARY KEY, before INTEGER, after INTEGER, removed INTEGER, folder INTEGER);
        CREATE TABLE IF NOT EXISTS map_history(day INTEGER NOT NULL, path TEXT NOT NULL, bytes INTEGER NOT NULL, PRIMARY KEY(day,path));
        CREATE INDEX IF NOT EXISTS map_history_path_day ON map_history(path,day);
        CREATE TABLE IF NOT EXISTS growth_changes(path TEXT PRIMARY KEY, reason INTEGER, regrew INTEGER);
        CREATE TABLE IF NOT EXISTS growth_day(day INTEGER, path TEXT, status INTEGER, dropped INTEGER, regrew INTEGER, PRIMARY KEY(day,path));
        CREATE INDEX IF NOT EXISTS growth_drops ON growth_day(path,day) WHERE dropped=1;
        """)
        try ReadIssueStore.install(db)
        let status = try Statement(db, """
            SELECT COALESCE((SELECT unknown_errors FROM map_info LIMIT 1),errors) FROM state
            WHERE EXISTS(SELECT 1 FROM node WHERE id=1 AND parent=0)
            """)
        hadBaseline = try status.next()
        let unknown = hadBaseline ? status.int(0) : 0
        unknownErrors = branches.contains(store.root) ? 0 : unknown
        priorCoverage = try GrowthCoverage(db, root: store.root, scope: scope, unknown: unknown > 0)
        var baseline = try GrowthSample(db, scope, hadBaseline ? old : nil)
        for (path,bytes) in removals { baseline.items[path] = GrowthItem(bytes:bytes,folder:true) }
        previous = baseline
        priorAncestors = try Self.ancestors(db,store:store,branches:branches)
    }

    private static func ancestors(_ db: Database, store: DiskIndex, branches: Set<String>) throws -> [String:Int64] {
        var values = [String:Int64]()
        for branch in branches where values[parentDir(branch)] == nil {
            values.merge(try GrowthSample.ancestors(db,store:store,scope:branch)) { old,_ in old }
        }
        return values
    }

    private func covers(_ path: String) -> Bool {
        if branches.count == 1 { return DiskIndex.contained(path,in:scope) }
        var cursor = path
        while cursor != root && cursor != "/" {
            if branches.contains(cursor) { return true }
            cursor = parentDir(cursor)
        }
        return false
    }

    func finish(_ store: DiskIndex, issues: [ScanIssue], retainedChecks: [String:Int64] = [:], now: Date = Date()) throws {
        let full = branches.contains(root)
        let id = branches.count == 1 ? try store.node(scope, in: db) : nil
        if full {
            try db.exec("DELETE FROM checked; DELETE FROM read_errors; DELETE FROM state; INSERT INTO state VALUES(0,0)")
        } else {
            // Binary prefix interval avoids LIKE wildcards in real filenames.
            for table in ["checked", "read_errors"] {
                let clear = try Statement(db, "DELETE FROM \(table) WHERE path=? OR (path>=? AND path<?)")
                for branch in branches {
                    try clear.bind(1, branch); try clear.bind(2, branch + "/"); try clear.bind(3, branch + "0")
                    try clear.run()
                }
            }
        }
        if id != nil {
            let date = try Statement(db, "INSERT INTO checked VALUES(?,?)")
            try date.bind(1, scope); date.bind(2, Int64(now.timeIntervalSince1970 * 1000)); try date.run()
        }
        if !retainedChecks.isEmpty {
            let date = try Statement(db,"INSERT OR REPLACE INTO checked VALUES(?,?)")
            for (path,ms) in retainedChecks {
                try date.bind(1,path); date.bind(2,ms); try date.run()
            }
        }
        try ReadIssueStore.insert(issues, in:db)
        let stamp = try Statement(db, "UPDATE state SET updated=?, errors=?+(SELECT count(*) FROM read_errors)")
        stamp.bind(1, Int64(now.timeIntervalSince1970)); stamp.bind(2, unknownErrors); try stamp.run()
        try db.exec("DELETE FROM map_info; DELETE FROM changes; DELETE FROM growth_changes")
        let info = try Statement(db, "INSERT INTO map_info VALUES(?,?,?,?)")
        try info.bind(1, root); try info.bind(2, scope)
        info.bind(3, hadBaseline ? 1 : 0); info.bind(4, unknownErrors); try info.run()

        var old = previous
        var current = try GrowthSample(db, scope, id)
        if hadBaseline && previous.limited {
            // The writer is still in its WAL transaction. A short-lived reader
            // can resolve paths that entered the sample against the committed map.
            let committed = try Database(store.url, write: false)
            for path in current.items.keys where old.items[path] == nil && parentDir(path) != scope {
                try old.resolve(path, store: store, db: committed)
            }
        }
        if current.limited {
            for path in old.items.keys where current.items[path] == nil && parentDir(path) != scope {
                try current.resolve(path, store: store, db: db)
            }
        }
        let coverage = try GrowthCoverage(db, root: root, scope: scope, unknown: unknownErrors > 0)
        var changes = [String: SizeChange]()
        if hadBaseline {
            for path in Set(old.items.keys).union(current.items.keys) {
                let before = old.items[path], after = current.items[path]
                let earlier = priorCoverage.status(path, present: before != nil)
                let later = coverage.status(path, present: after != nil)
                let reason = GrowthReason.comparison(before: earlier, after: later)
                guard before?.bytes != after?.bytes || earlier != later else { continue }
                changes[path] = SizeChange(path: path, before: before?.bytes ?? 0, after: after?.bytes ?? 0,
                    removed: after == nil, folder: (after ?? before)?.folder == true, reason: reason)
            }
        }
        try saveDay(store, current: current.items, coverage: coverage, changes: changes, now: now)
        guard !changes.isEmpty else { return }
        let change = try Statement(db, "INSERT INTO changes VALUES(?,?,?,?,?)")
        let detail = try Statement(db, """
            INSERT INTO growth_changes VALUES(?,?,? AND EXISTS(
                SELECT 1 FROM growth_day WHERE path=? AND day>=? AND day<=? AND dropped=1
            ))
            """)
        let day = Calendar.current.startOfDay(for: now)
        let threshold = Calendar.current.date(byAdding: .day, value: -30, to: day) ?? day
        for item in changes.values {
            try change.bind(1, item.path); change.bind(2, item.before); change.bind(3, item.after)
            change.bind(4, item.removed ? 1 : 0); change.bind(5, item.folder ? 1 : 0)
            try change.run()
            try detail.bind(1, item.path); detail.bind(2, item.reason.rawValue)
            detail.bind(3, item.reason.comparable && item.delta > 0 ? 1 : 0)
            try detail.bind(4, item.path); detail.bind(5, Int64(threshold.timeIntervalSince1970))
            detail.bind(6, Int64(day.timeIntervalSince1970)); try detail.run()
        }
    }

    // Deleted hard links can assign bytes to an otherwise untouched sibling.
    // Reconcile only today's bounded sample, preserving coverage and trends:
    // ownership redistribution is not new filesystem growth.
    func reconcileLinkOwners(_ store: DiskIndex, now: Date) throws {
        let day = Int64(Calendar.current.startOfDay(for:now).timeIntervalSince1970)
        let today = try Statement(db,"SELECT path,bytes FROM map_history WHERE day=?")
        today.bind(1,day)
        let size = try Statement(db,"SELECT bytes FROM node WHERE id=?")
        var changes = [String:Int64]()
        while try today.next() {
            let path = today.text(0)
            guard !covers(path), let id = try store.node(path,in:db) else { continue }
            size.reset(); size.bind(1,id)
            if try size.next(), size.int(0) != today.int(1) { changes[path] = size.int(0) }
        }
        let update = try Statement(db,"UPDATE map_history SET bytes=? WHERE day=? AND path=?")
        for (path,bytes) in changes {
            update.bind(1,bytes); update.bind(2,day); try update.bind(3,path); try update.run()
        }
    }

    private func saveDay(_ store: DiskIndex, current: [String: GrowthItem], coverage: GrowthCoverage,
                         changes: [String: SizeChange], now: Date) throws {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: now)
        let stamp = Int64(day.timeIntervalSince1970)
        if let cutoff = calendar.date(byAdding: .day, value: -399, to: day) {
            for table in ["map_history", "growth_day"] {
                let prune = try Statement(db, "DELETE FROM \(table) WHERE day < ?")
                prune.bind(1, Int64(cutoff.timeIntervalSince1970)); try prune.run()
            }
        }
        var samples = current.filter { $0.value.folder }.mapValues(\.bytes)
        for item in changes.values where item.removed && item.folder { samples[item.path] = 0 }
        let ancestors = try Self.ancestors(db,store:store,branches:branches)
        samples.merge(ancestors) { _, settled in settled }
        let today = try Statement(db, """
            SELECT m.path,g.dropped,g.regrew,g.status FROM map_history m
            LEFT JOIN growth_day g ON g.path=m.path AND g.day=m.day WHERE m.day=?
            """)
        today.bind(1, stamp)
        var reserved = Set<String>(), drops = Set<String>(), regrowth = Set<String>()
        var removed = Set<String>()
        while try today.next() {
            let path = today.text(0)
            if today.int(1) != 0 { drops.insert(path) }
            if today.int(2) != 0 { regrowth.insert(path) }
            if !covers(path) {
                reserved.insert(path)
            } else if today.int(3) == GrowthReason.removed.rawValue, samples[path] == nil,
                      try store.node(path, in: db) == nil {
                // A second scan of the same day must not erase the observed
                // drop to zero when a cleanup removed a directory entirely.
                samples[path] = 0
                removed.insert(path)
            }
        }
        for table in ["map_history", "growth_day"] {
            let clear = try Statement(db, branches.contains(root) ? "DELETE FROM \(table) WHERE day=?" :
                "DELETE FROM \(table) WHERE day=? AND (path=? OR (path>=? AND path<?))")
            clear.bind(1, stamp)
            for branch in branches {
                if branch != root {
                    try clear.bind(2, branch); try clear.bind(3, branch + "/"); try clear.bind(4, branch + "0")
                }
                try clear.run()
            }
        }
        let save = try Statement(db, "INSERT OR REPLACE INTO map_history(day,path,bytes) VALUES(?,?,?)")
        let mark = try Statement(db, "INSERT OR REPLACE INTO growth_day VALUES(?,?,?,?,?)")
        let priorDrop = try Statement(db, "SELECT 1 FROM growth_day WHERE path=? AND day>=? AND day<? AND dropped=1 LIMIT 1")
        let threshold = calendar.date(byAdding: .day, value: -30, to: day) ?? day
        priorDrop.bind(2, Int64(threshold.timeIntervalSince1970)); priorDrop.bind(3, stamp)
        var top = reserved.filter { $0 != root && parentDir($0) == root }.count
        var nested = reserved.count - top - (reserved.contains(root) ? 1 : 0)
        let ordered = samples.sorted {
            let a = changes[$0.key]?.delta.magnitude ?? 0, b = changes[$1.key]?.delta.magnitude ?? 0
            let firstTop = parentDir($0.key) == root, secondTop = parentDir($1.key) == root
            if firstTop != secondTop { return firstTop }
            if !firstTop && a != b { return a > b }
            return $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }
        for (path, bytes) in ordered {
            let change = changes[path]
            if path != root && !reserved.contains(path) {
                if parentDir(path) == root {
                    guard top < 100 else { continue }
                    top += 1
                } else {
                    guard nested < Self.nestedLimit, bytes > 0 || change != nil || drops.contains(path) else { continue }
                    nested += 1
                }
            }
            let status = coverage.status(path, present: change?.removed != true && !removed.contains(path))
            var delta = change?.reason.comparable == true ? change?.delta ?? 0 : 0
            if let before = priorAncestors[path], status == .measured,
               priorCoverage.status(path, present: true) == .measured {
                delta = bytes - before
            }
            if delta > 0 {
                priorDrop.reset(); try priorDrop.bind(1, path)
                if try priorDrop.next() || drops.contains(path) { regrowth.insert(path) }
            }
            save.bind(1, stamp); try save.bind(2, path); save.bind(3, bytes); try save.run()
            mark.bind(1, stamp); try mark.bind(2, path); mark.bind(3, status.rawValue)
            mark.bind(4, delta < 0 || drops.contains(path) ? 1 : 0)
            mark.bind(5, regrowth.contains(path) ? 1 : 0)
            try mark.run()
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
            try loadHistory(db, path: path)
        }
        let lookup = try Statement(db, "SELECT ms FROM checked WHERE path=?")
        var held: Statement?
        if try Statement(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='read_errors'").next() {
            let hasRetention = try Statement(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='retained_paths'").next()
            held = try Statement(db, hasRetention
                ? "SELECT COALESCE((SELECT checked_ms FROM retained_paths WHERE path=?1),0) WHERE EXISTS(SELECT 1 FROM read_errors WHERE path=?1)"
                : "SELECT 0 FROM read_errors WHERE path=?1 LIMIT 1")
        }
        var cursor = path
        var found = false
        while DiskIndex.contained(cursor, in:root) {
            if !found, let held {
                held.reset(); try held.bind(1,cursor)
                if try held.next() {
                    if held.int(0) > 0 { scanned = Date(timeIntervalSince1970:Double(held.int(0)) / 1000) }
                    found = true
                }
            }
            lookup.reset(); try lookup.bind(1,cursor)
            if try lookup.next() {
                let ms = lookup.int(0)
                let stamp = ms > 0 ? Date(timeIntervalSince1970:Double(ms) / 1000) : nil
                if !found { scanned = stamp; found = true }
                if cursor == root { full = stamp }
            }
            if cursor == root || cursor == "/" { break }
            cursor = parentDir(cursor)
        }
        guard compared else { return }
        let count = try Statement(db, "SELECT count(*) FROM changes")
        if try count.next() { changeCount = Int(count.int(0)) }
        let detailed = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='growth_changes'").next()
        let rows = try Statement(db, """
            SELECT c.path,c.before,c.after,c.removed,c.folder,\(detailed ? "g.reason,g.regrew" : "0,0")
            FROM changes c \(detailed ? "LEFT JOIN growth_changes g ON g.path=c.path" : "")
            ORDER BY abs(c.after-c.before) DESC,length(c.path) DESC,c.path LIMIT 100
            """)
        while try rows.next() {
            let reason: GrowthReason = !detailed && (rows.int(1) == 0 || legacyErrors > 0)
                ? .uncertain : GrowthReason(rawValue: rows.int(5)) ?? .uncertain
            changes.append(SizeChange(path: rows.text(0), before: rows.int(1), after: rows.int(2),
                                      removed: rows.int(3) != 0, folder: rows.int(4) != 0,
                                      reason: reason, regrew: rows.int(6) != 0))
        }
    }

    private mutating func loadHistory(_ db: Database, path: String) throws {
        let marked = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='growth_day'").next()
        let points = try Statement(db, """
            SELECT m.day,m.bytes,\(marked ? "g.status,g.regrew" : "0,0") FROM map_history m
            \(marked ? "LEFT JOIN growth_day g ON m.day=g.day AND m.path=g.path" : "")
            WHERE m.path=? ORDER BY m.day DESC LIMIT 31
            """)
        try points.bind(1, path)
        while try points.next() {
            history.append(HistoryPoint(day: Date(timeIntervalSince1970: Double(points.int(0))), bytes: points.int(1),
                                        status: GrowthReason(rawValue: points.int(2)) ?? .uncertain,
                                        regrew: points.int(3) != 0))
        }
        history.reverse()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let joins = """
            LEFT JOIN growth_day past ON past.day=old.day AND past.path=old.path
            LEFT JOIN growth_day recent ON recent.day=current.day AND recent.path=current.path
            """
        // A legacy zero can be an unreadable path. Keep the raw measurement
        // but do not count that transition as verified growth.
        let legacy = "CASE WHEN old.bytes=0 THEN \(GrowthReason.uncertain.rawValue) ELSE 0 END"
        let statuses = marked ? "COALESCE(past.status,\(legacy)),recent.status" : "\(legacy),0"
        let compare = try Statement(db, """
            SELECT old.path, current.bytes-old.bytes,\(statuses)
            FROM map_history old JOIN map_history current ON current.path=old.path AND current.day=?
            \(marked ? joins : "")
            WHERE old.day=? AND (current.bytes!=old.bytes \(marked ? "OR past.status IS NOT recent.status" : ""))
            ORDER BY abs(current.bytes-old.bytes) DESC,length(old.path) DESC,old.path
            """)
        for days in [1, 7, 30] {
            guard let prior = calendar.date(byAdding: .day, value: -days, to: today) else { continue }
            compare.reset()
            compare.bind(1, Int64(today.timeIntervalSince1970))
            compare.bind(2, Int64(prior.timeIntervalSince1970))
            while try compare.next() {
                let folder = compare.text(0)
                guard DiskIndex.contained(folder, in: path) else { continue }
                let before = GrowthReason(rawValue: compare.int(2)) ?? .uncertain
                let after = GrowthReason(rawValue: compare.int(3)) ?? .uncertain
                historyChanges.append(HistoryComparison(path: folder, days: days, delta: compare.int(1),
                    reason: .comparison(before: before, after: after)))
            }
        }
    }
}

struct HistoryPoint: Identifiable {
    let day: Date
    let bytes: Int64
    var status: GrowthReason = .measured
    var regrew = false
    var id: Int64 { Int64(day.timeIntervalSince1970) }
}

struct HistoryComparison: Identifiable {
    let path: String
    let days: Int
    let delta: Int64
    var reason: GrowthReason = .measured
    var id: String { "\(days):\(path)" }
}
