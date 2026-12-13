import Foundation
import FSQScan

// A path can be absent because it fell outside the sample. Only a confirmed
// absence in the index can be presented as a new or removed item.
enum GrowthReason: Int64 {
    case measured, added, removed, restored, incomplete, uncertain

    var comparable: Bool { self == .measured || self == .added || self == .removed }

    static func comparison(before: GrowthReason, after: GrowthReason) -> GrowthReason {
        if after == .incomplete { return .incomplete }
        if before == .incomplete { return after == .removed ? .uncertain : .restored }
        if before == .uncertain || after == .uncertain { return .uncertain }
        if after == .removed { return .removed }
        return before == .removed ? .added : .measured
    }
}

struct GrowthItem {
    let bytes: Int64
    let folder: Bool
}

// Use cached aggregates, never a second filesystem scan. A priority queue in
// SQLite expands the largest branches first, skipping leaf folders and stopping
// at package payloads. The direct children remain available as in v0.4.
struct GrowthSample {
    static let limit = 768
    var items = [String: GrowthItem]()
    var limited = false

    init(_ db: Database, _ scope: String, _ id: Int64?) throws {
        guard let id else { return }
        let row = try Statement(db, "SELECT bytes,kind,folders FROM node WHERE id=?")
        row.bind(1, id)
        guard try row.next() else { return }
        items[scope] = GrowthItem(bytes: row.int(0), folder: row.int(1) == Int64(kindDir))
        guard row.int(2) > 1 else { return }
        let children = try Statement(db, "SELECT name,bytes FROM node WHERE parent=? AND kind=?")
        children.bind(1, id); children.bind(2, Int64(kindDir))
        while try children.next() {
            items[joinPath(scope, children.text(0))] = GrowthItem(bytes: children.int(1), folder: true)
        }
        guard row.int(2) > Int64(items.count) else { return }
        let nested = try Statement(db, """
            WITH RECURSIVE folders(id,path,bytes,expand,depth) AS (
              SELECT ?,?,0,1,0
              UNION ALL
              SELECT n.id,f.path||'/'||n.name,n.bytes,
                     n.folders>1 AND n.name NOT IN ('node_modules','.git','Pods','.build'),
                     f.depth+1
              FROM folders f JOIN node n ON n.parent=f.id
              WHERE f.expand AND f.depth<24 AND n.kind=?
              ORDER BY 3 DESC,2 LIMIT \(Self.limit + 1)
            )
            SELECT path,bytes FROM folders WHERE depth>0
            """)
        nested.bind(1, id); try nested.bind(2, scope == "/" ? "" : scope); nested.bind(3, Int64(kindDir))
        var count = 0
        while try nested.next() {
            count += 1
            items[nested.text(0)] = GrowthItem(bytes: nested.int(1), folder: true)
        }
        limited = count == Self.limit
    }

    static func ancestors(_ db: Database, store: DiskIndex, scope: String) throws -> [String: Int64] {
        // A file refresh follows only the ancestor chain; use settled totals,
        // including any hard-link adjustments, without looking at siblings.
        var samples = [String: Int64]()
        let root = store.root
        if scope != root, let parent = try store.node(parentDir(scope), in: db) {
            let ancestors = try Statement(db, """
                WITH RECURSIVE chain(id,depth) AS (
                    SELECT ?,0 UNION ALL
                    SELECT n.parent,depth+1 FROM chain c JOIN node n ON n.id=c.id WHERE n.parent>0 AND depth<1024
                )
                SELECT n.bytes FROM chain c JOIN node n ON n.id=c.id ORDER BY c.depth
                """)
            ancestors.bind(1, parent)
            var cursor = parentDir(scope)
            while try ancestors.next() {
                samples[cursor] = ancestors.int(0)
                if cursor == root { break }
                cursor = parentDir(cursor)
            }
        }
        return samples
    }

    // Resolve a displaced sample with indexed component lookups. No sibling scan.
    mutating func resolve(_ path: String, store: DiskIndex, db: Database) throws {
        guard let id = try store.node(path, in: db) else { return }
        let row = try Statement(db, "SELECT bytes,kind FROM node WHERE id=?")
        row.bind(1, id)
        if try row.next(), row.int(1) == Int64(kindDir) {
            items[path] = GrowthItem(bytes: row.int(0), folder: true)
        }
    }
}

// Errors affect the failing path, its descendants and aggregate ancestors.
// A permission change in A must never invalidate measurements of sibling AB.
struct GrowthCoverage {
    private var failed = Set<String>()
    private var affected = Set<String>()
    private let unknown: Bool
    private var verifiedBranch: String?

    init(_ db: Database, root: String, scope: String, unknown: Bool) throws {
        self.unknown = unknown
        if unknown && scope != root {
            // Older databases only recorded an aggregate error count. Once a
            // subtree has been fully refreshed, that branch has its own baseline.
            let known = try Statement(db, "SELECT 1 FROM checked WHERE path=?")
            var cursor = scope
            while cursor != root && cursor != "/" {
                known.reset(); try known.bind(1,cursor)
                if try known.next() { verifiedBranch = cursor }
                cursor = parentDir(cursor)
            }
        }
        let errors = try Statement(db, "SELECT path FROM read_errors WHERE path=? OR (path>=? AND path<?)")
        let prefix = scope == "/" ? "/" : scope + "/"
        try errors.bind(1, scope); try errors.bind(2, prefix); try errors.bind(3, scope == "/" ? "0" : scope + "0")
        while try errors.next() {
            var path = errors.text(0)
            failed.insert(path)
            while affected.insert(path).inserted && path != root && path != "/" {
                path = parentDir(path)
            }
        }
        if root != scope {
            // A partial scan only needs to know whether an ancestor's aggregate
            // is incomplete. Do not enumerate unrelated errors.
            var path = parentDir(scope)
            let check = try Statement(db, """
                SELECT EXISTS(SELECT 1 FROM read_errors WHERE path=?),
                       EXISTS(SELECT 1 FROM read_errors WHERE path>=? AND path<?)
                """)
            while true {
                check.reset()
                try check.bind(1, path); try check.bind(2, path == "/" ? "/" : path + "/")
                try check.bind(3, path == "/" ? "0" : path + "0")
                if try check.next() {
                    if check.int(0) != 0 { failed.insert(path); affected.insert(path) }
                    if check.int(1) != 0 { affected.insert(path) }
                }
                if path == root || path == "/" { break }
                path = parentDir(path)
            }
        }
    }

    func status(_ path: String, present: Bool) -> GrowthReason {
        if unknown, verifiedBranch.map({ DiskIndex.contained(path, in:$0) }) != true { return .uncertain }
        if affected.contains(path) { return .incomplete }
        if !failed.isEmpty {
            var cursor = path
            while cursor != "/" && cursor != "." {
                cursor = parentDir(cursor)
                if failed.contains(cursor) { return .incomplete }
            }
        }
        return present ? .measured : .removed
    }
}
