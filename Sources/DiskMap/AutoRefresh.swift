import Darwin
import Foundation
import FSQScan

// Coalesce nested notifications. When a burst is too large, leave its orange
// markers in FolderChanges for manual review instead of chasing every write.
struct AutoRefreshQueue {
    static let limit = 128
    static let entryLimit = 50_000
    private(set) var paths = Set<String>()
    private(set) var overflowed = false

    mutating func add(_ path: String, root: String) {
        guard !overflowed, path != root, DiskIndex.contained(path, in:root),
              !path.contains("//"), !path.split(separator:"/").contains(where:{ $0 == "." || $0 == ".." }) else { return }
        if paths.contains(where:{ DiskIndex.contained(path, in:$0) }) { return }
        paths = paths.filter { !DiskIndex.contained($0, in:path) }
        if paths.count >= Self.limit {
            overflowed = true
            paths.removeAll()
        } else { paths.insert(path) }
    }

    mutating func takeNext() -> String? {
        guard let path = paths.min() else { return nil }
        paths.remove(path)
        return path
    }

    mutating func acknowledge(_ scope: String, pending: [String:UInt64], full: Bool) {
        if full || pending.count < Self.limit { overflowed = false }
        paths = paths.filter { !DiskIndex.contained($0, in:scope) || pending[$0] != nil }
    }

    // Resolve paths on the background worker. Never turn a file at the top level
    // of an index into a full refresh, or a small event into a large folder scan.
    static func target(_ changed: String, in index: DiskIndex) throws -> String? {
        guard changed != index.root, DiskIndex.contained(changed,in:index.root) else { return nil }
        let db = try Database(index.url, write:false)
        return try db.transaction(write:false) {
            if try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='denied_paths'").next() {
                let blocked = try Statement(db, "SELECT 1 FROM denied_paths WHERE path=? AND attempts>=2")
                var candidate = changed
                while DiskIndex.contained(candidate, in:index.root) {
                    blocked.reset(); try blocked.bind(1,candidate)
                    if try blocked.next() { return nil }
                    if candidate == index.root { break }
                    candidate = parentDir(candidate)
                }
            }
            let count = try Statement(db, "SELECT files+folders FROM node WHERE id=?")
            func bounded(_ path: String) throws -> Bool {
                guard path != index.root, let id = try index.node(path,in:db) else { return false }
                count.reset(); count.bind(1,id)
                return try count.next() && count.int(0) <= Self.entryLimit
            }
            var info = stat()
            let live = lstat(changed,&info) == 0
            if !live && errno != ENOENT { return nil }
            if live && info.st_mode & S_IFMT == S_IFDIR {
                return try bounded(changed) ? changed : nil
            }
            let parent = parentDir(changed)
            if try bounded(parent) { return parent }
            if try bounded(changed) { return changed }
            guard live, info.st_mode & S_IFMT == S_IFREG,
                  try index.node(changed,in:db) == nil, try index.node(parent,in:db) != nil else { return nil }
            return changed
        }
    }
}
