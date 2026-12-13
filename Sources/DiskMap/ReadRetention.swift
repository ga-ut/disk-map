import Darwin
import Foundation
import FSQScan

// The writer holds BEGIN IMMEDIATE. A separate WAL reader can still see the
// previous committed tree. Copy only branches that could not be enumerated.
struct ReadRetention {
    private let db: Database
    private let scope: String
    private var attempts = [String: Int64]()
    private var retained = [String: Int64]()
    private(set) var blocked = [String: Int32]()

    static func install(_ db: Database) throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS retained_paths(path TEXT PRIMARY KEY, checked_ms INTEGER);
            CREATE TABLE IF NOT EXISTS denied_paths(path TEXT PRIMARY KEY, attempts INTEGER);
            """)
    }

    init(_ db: Database, scope: String, automatic: Bool) throws {
        self.db = db
        self.scope = scope
        try Self.install(db)
        let denied = try range("SELECT path,attempts FROM denied_paths")
        while try denied.next() {
            let path = denied.text(0)
            attempts[path] = denied.int(1)
            if automatic, denied.int(1) >= 2 { blocked[path] = EACCES }
        }
        if !blocked.isEmpty, try Self.hasTable("read_issue_codes", db) {
            let q = try range("SELECT path,code FROM read_issue_codes")
            while try q.next() {
                let code = Int32(clamping: q.int(1))
                if blocked[q.text(0)] != nil, ReadReason(code) == .permission { blocked[q.text(0)] = code }
            }
        }
        let prior = try range("SELECT path,checked_ms FROM retained_paths")
        while try prior.next() { retained[prior.text(0)] = prior.int(1) }
    }

    private static func hasTable(_ table: String, _ db: Database) throws -> Bool {
        let q = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?")
        try q.bind(1, table)
        return try q.next()
    }

    private func range(_ sql: String) throws -> Statement {
        let q = try Statement(db, sql + " WHERE path=? OR (path>=? AND path<?)")
        try q.bind(1,scope); try q.bind(2,scope == "/" ? "/" : scope + "/")
        try q.bind(3,scope == "/" ? "0" : scope + "0")
        return q
    }

    // A denied selection rolls back the map. Keep only the retry budget,
    // independent of committed coverage, and never mask the original failure.
    static func noteDenial(_ db: Database, path: String) throws {
        try db.transaction(write: true) {
            guard try hasTable("state", db), try Statement(db,"SELECT 1 FROM state").next() else { return }
            try install(db)
            let row = try Statement(db, """
                INSERT INTO denied_paths VALUES(?,1)
                ON CONFLICT(path) DO UPDATE SET attempts=min(2,attempts+1)
                """)
            try row.bind(1, path); try row.run()
        }
    }

    func apply(to writer: IndexWriter, store: DiskIndex, issues: [ScanIssue], hadBaseline: Bool,
               cancelled: () -> Bool, progress: (Int,Int) -> Void) throws -> [String:Int64] {
        var checks = [String:Int64]()
        try range("DELETE FROM retained_paths").run()
        try range("DELETE FROM denied_paths").run()
        let denied = Set(issues.filter { ReadReason($0.code) == .permission }.map(\.path))
        guard !denied.isEmpty else { return checks }
        let record = try Statement(db, "INSERT INTO denied_paths VALUES(?,?)")
        for path in denied {
            try record.bind(1, path)
            record.bind(2, min(2, (attempts[path] ?? 0) + (blocked[path] == nil ? 1 : 0)))
            try record.run()
        }
        guard hadBaseline else { return checks }
        let prior = try Database(store.url, write:false)
        try prior.transaction(write:false) {
            let known = try Self.hasTable("checked", prior) ? Statement(prior, "SELECT ms FROM checked WHERE path=?") : nil
            let descendants = try known == nil ? nil : Statement(prior, "SELECT path,ms FROM checked WHERE path>=? AND path<?")
            let failed = try Self.hasTable("read_errors", prior) ? Statement(prior, "SELECT 1 FROM read_errors WHERE path=?") : nil
            let activity = try Self.hasTable("project_activity", prior)
                ? Statement(prior, "SELECT path,modified FROM project_activity WHERE path=? OR (path>=? AND path<?)") : nil
            let stamp = try Statement(db, "INSERT INTO retained_paths VALUES(?,?)")
            let project = try Statement(db, "INSERT OR REPLACE INTO project_activity VALUES(?,?)")
            func previousDate(_ path: String) throws -> Int64 {
                var cursor = path
                while DiskIndex.contained(cursor, in: store.root) {
                    if let date = retained[cursor] { return date }
                    if let known {
                        known.reset(); try known.bind(1,cursor)
                        if try known.next() { return known.int(0) }
                    }
                    if cursor == store.root { break }
                    cursor = parentDir(cursor)
                }
                return 0
            }
            for path in denied.sorted() {
                if cancelled() { throw CancellationError() }
                guard path != scope, DiskIndex.contained(path, in:scope) else { continue }
                var ancestor = parentDir(path)
                while ancestor != scope && !denied.contains(ancestor) { ancestor = parentDir(ancestor) }
                guard ancestor == scope, let old = try store.node(path,in:prior),
                      let parent = try store.node(parentDir(path),in:db) else { continue }
                if let failed, retained[path] == nil {
                    failed.reset(); try failed.bind(1,path)
                    // An inaccessible stub from a previous run is not a snapshot.
                    if try failed.next() { continue }
                }
                guard try writer.restore(old, from:prior, replacing:store.node(path,in:db), parent:parent,
                                         cancelled:cancelled, progress:progress) else { continue }
                // More recent manual refreshes within this branch have their own timestamps.
                if let descendants {
                    descendants.reset(); try descendants.bind(1,path + "/"); try descendants.bind(2,path + "0")
                    while try descendants.next() { checks[descendants.text(0)] = descendants.int(1) }
                }
                for (child,ms) in retained where child != path && DiskIndex.contained(child,in:path) {
                    checks[child] = ms
                }
                try stamp.bind(1,path); stamp.bind(2,try previousDate(path)); try stamp.run()
                if let activity {
                    activity.reset(); try activity.bind(1,path)
                    try activity.bind(2,path + "/"); try activity.bind(3,path + "0")
                    while try activity.next() {
                        try project.bind(1,activity.text(0)); project.bind(2,activity.int(1)); try project.run()
                    }
                }
            }
        }
        return checks
    }
}

extension IndexWriter {
    func restore(_ old: Int64, from prior: Database, replacing placeholder: Int64?, parent: Int64,
                 cancelled: () -> Bool, progress: (Int,Int) -> Void) throws -> Bool {
        let columns = "SELECT id,name,kind,bytes,files,folders,raw,dev,ino,linked FROM node WHERE "
        let first = try Statement(prior, columns + "id=?")
        first.bind(1,old)
        guard try first.next() else { return false }
        if let placeholder {
            let check = try Statement(db, "SELECT kind,dev,ino FROM node WHERE id=?")
            check.bind(1,placeholder)
            guard try check.next(), check.int(0) == first.int(2),
                  check.int(2) == 0 || first.int(8) == 0 ||
                    (check.int(1) == first.int(7) && check.int(2) == first.int(8)) else { return false }
            try remove(placeholder,parent:parent)
        }
        var folders = [(Int64,Int64)]()
        func copy(_ q: Statement, parent: Int64) throws {
            let kind = UInt8(clamping:q.int(2))
            let id = try add(parent:parent, name:q.text(1), kind:kind, bytes:q.int(3), files:q.int(4),
                             folders:q.int(5), device:Int32(truncatingIfNeeded:q.int(7)), inode:UInt64(bitPattern:q.int(8)),
                             linked:q.int(9) != 0, cachedRaw:q.int(6))
            if kind == kindDir { folders.append((q.int(0),id)) }
        }
        try copy(first,parent:parent)
        let children = try Statement(prior, columns + "parent=?")
        var copied = 0
        let total = Int(first.int(4) + first.int(5))
        while let (source,destination) = folders.popLast() {
            children.reset(); children.bind(1,source)
            while try children.next() {
                if copied.isMultiple(of:1024), cancelled() { throw CancellationError() }
                try copy(children,parent:destination)
                copied += 1
                if copied.isMultiple(of:16384) { progress(copied,total) }
            }
        }
        try adjust(parent, bytes:first.int(3), files:first.int(4), folders:first.int(5))
        return true
    }
}
