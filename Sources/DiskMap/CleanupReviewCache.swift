import Foundation
import FSQScan

/// Owned by one explorer session. Lookups never touch the disk. A saved review
/// is only for display. TrashRequest still validates its permit before moving.
struct CleanupReviewCache {
    private struct Key: Hashable {
        let index: URL
        let path: String
    }

    private struct Record {
        let item: CleanupItem
        let review: CleanupReview
        let checked: Date

        func valid(at now: Date) -> Bool {
            let lifetime: TimeInterval
            switch review.assessment.risk {
            case .candidate: lifetime = 600
            case .review, .protected: lifetime = 120
            case .busy, .unknown: lifetime = 10
            }
            return (0..<lifetime).contains(now.timeIntervalSince(checked))
        }
    }

    private let capacity: Int
    private var records = [Key:Record]()
    var count: Int { records.count }

    init(capacity: Int = 4096) { self.capacity = max(0,capacity) }

    private static func matches(_ a: CleanupItem, _ b: CleanupItem) -> Bool {
        a.id == b.id && a.category == b.category && a.project == b.project &&
        a.entry.kind == b.entry.kind && a.entry.device == b.entry.device &&
        a.entry.inode == b.entry.inode && a.bytes == b.bytes && a.files == b.files
    }

    mutating func store(_ review: CleanupReview, for item: CleanupItem, index: DiskIndex, now: Date = Date()) {
        guard capacity > 0, DiskIndex.contained(item.id,in:index.root) else { return }
        let key = Key(index:index.url,path:item.id)
        if let permit = review.permit, !Self.matches(permit.item,item) {
            records.removeValue(forKey:key)
            return
        }
        if records.count >= capacity, records[key] == nil {
            records = records.filter { $0.value.valid(at:now) }
            if records.count >= capacity, let oldest = records.min(by:{ $0.value.checked < $1.value.checked }) {
                records.removeValue(forKey:oldest.key)
            }
        }
        records[key] = Record(item:item,review:review,checked:now)
    }

    mutating func lookup(_ item: CleanupItem, index: DiskIndex, now: Date = Date()) -> CleanupReview? {
        let key = Key(index:index.url,path:item.id)
        guard let record = records[key] else { return nil }
        guard record.valid(at:now), Self.matches(record.item,item) else {
            records.removeValue(forKey:key)
            return nil
        }
        return record.review
    }

    mutating func clear() { records.removeAll() }

    // Snapshot on the persistence queue, not the main actor. Include results
    // outside the current folder when navigating within the same disk map.
    func save(index: DiskIndex, since: UInt64, scope: String) {
        let values = records.filter { $0.key.index == index.url }.values
        let reviews = Dictionary(uniqueKeysWithValues: values.map { ($0.item.id, $0.review) })
        CleanupHistory(index:index).save(items:values.map(\.item), reviews:reviews, since:since, scope:scope)
    }

    // A change to a Git index, ignore rule or build marker may affect every
    // candidate below its parent even if none of their own files changed.
    private static let markers: Set<String> = [
        ".git", ".gitignore", ".gitmodules", "package.swift", "package.json", "cargo.toml",
        "settings.gradle", "build.gradle", "settings.gradle.kts", "build.gradle.kts", "cmakelists.txt"
    ]

    static func affectedRoot(_ path: String) -> String {
        let change = path.lowercased()
        for marker in ["/.git/", ".xcodeproj/", ".xcworkspace/"] {
            if let range = change.range(of:marker) {
                return parentDir(String(change[..<range.upperBound].dropLast()))
            }
        }
        let name = baseName(change)
        if markers.contains(name) || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") {
            return parentDir(change)
        }
        return change
    }

    static func affected(_ item: CleanupItem, by path: String) -> Bool {
        let change = affectedRoot(path), target = item.id.lowercased()
        return DiskIndex.contained(target,in:change) || DiskIndex.contained(change,in:target)
    }

    @discardableResult
    mutating func invalidate(_ path: String, index: DiskIndex) -> Set<String> {
        invalidate(paths:[path],index:index)
    }

    @discardableResult
    mutating func invalidate(paths: [String], index: DiskIndex) -> Set<String> {
        guard !paths.isEmpty, !records.isEmpty else { return [] }
        // Collapse event bursts into prefix sets instead of comparing every
        // cached candidate to every changed file on the main queue.
        let changed = Set(paths.filter { $0.hasPrefix("/") }.map(Self.affectedRoot))
        guard !changed.isEmpty else { return [] }
        let prefixes = changed.count <= 8 ? changed.map { $0 == "/" ? "/" : $0 + "/" } : []
        var ancestors = Set<String>()
        for path in changed {
            var cursor = path
            while cursor != "/", ancestors.insert(cursor).inserted { cursor = parentDir(cursor) }
        }
        var removed = Set<String>()
        for key in records.keys where key.index == index.url {
            var cursor = key.path.lowercased()
            if ancestors.contains(cursor) {
                removed.insert(key.path)
                continue
            }
            // Most live batches are tiny. Avoid allocating every ancestor
            // of every cached row on the main thread for a single write.
            if !prefixes.isEmpty {
                if prefixes.contains(where: { cursor.hasPrefix($0) }) { removed.insert(key.path) }
                continue
            }
            while cursor != "/", !changed.contains(cursor) {
                cursor = parentDir(cursor)
            }
            if changed.contains(cursor) { removed.insert(key.path) }
        }
        for path in removed { records.removeValue(forKey:Key(index:index.url,path:path)) }
        return removed
    }
}
