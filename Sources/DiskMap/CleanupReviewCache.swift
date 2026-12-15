import Foundation
import FSQScan

/// Owned by one explorer session. Lookups never touch the disk. A saved review
/// is only for display. TrashRequest still validates its permit before moving.
struct CleanupReviewCache {
    private struct Key: Hashable {
        let index: URL
        let path: String
    }

    private static let permitLifetime: TimeInterval = 600

    private struct Record {
        let item: CleanupItem
        let review: CleanupReview
        let checked: Date

        func valid(at now: Date) -> Bool {
            let lifetime: TimeInterval
            switch review.assessment.risk {
            case .candidate: lifetime = CleanupReviewCache.permitLifetime
            case .review, .protected: lifetime = 120
            case .busy, .unknown: lifetime = 10
            }
            return (0..<lifetime).contains(now.timeIntervalSince(checked))
        }
    }

    // Index only paths with cached reviews below them. Fold names for event
    // matching, retaining the original keys for case-sensitive volumes and
    // independent disk maps. A branch can itself be a reviewed candidate.
    private struct Branch {
        var exact = Set<Key>()
        var children = Set<String>()
        var isEmpty: Bool { exact.isEmpty && children.isEmpty }
    }

    private let capacity: Int
    private var records = [Key:Record]()
    private var branches = [String:Branch]()
    var count: Int { records.count }

    init(capacity: Int = 4096) { self.capacity = max(0,capacity) }

    static func matches(_ a: CleanupItem, _ b: CleanupItem) -> Bool {
        a.id == b.id && a.category == b.category && a.project == b.project &&
        a.entry.kind == b.entry.kind && a.entry.device == b.entry.device &&
        a.entry.inode == b.entry.inode && a.bytes == b.bytes && a.files == b.files
    }

    mutating func store(_ review: CleanupReview, for item: CleanupItem, index: DiskIndex, now: Date = Date()) {
        guard capacity > 0, DiskIndex.contained(item.id,in:index.root) else { return }
        let key = Key(index:index.url,path:item.id)
        if let permit = review.permit, !Self.matches(permit.item,item) {
            remove(key)
            return
        }
        if records.count >= capacity, records[key] == nil {
            let expired = records.compactMap { $0.value.valid(at:now) ? nil : $0.key }
            for key in expired { remove(key) }
            if records.count >= capacity, let oldest = records.min(by:{ $0.value.checked < $1.value.checked }) {
                remove(oldest.key)
            }
        }
        let record = Record(item:item,review:review,checked:now)
        guard records.updateValue(record,forKey:key) == nil else { return }
        var path = key.path.lowercased()
        branches[path,default:Branch()].exact.insert(key)
        while path != "/" {
            let parent = parentDir(path)
            guard branches[parent,default:Branch()].children.insert(path).inserted else { break }
            path = parent
        }
    }

    func permitDeadline(_ path: String, index: DiskIndex) -> Date? {
        guard let record = records[Key(index:index.url,path:path)], record.review.permit != nil else { return nil }
        return record.checked.addingTimeInterval(Self.permitLifetime)
    }

    mutating func lookup(_ item: CleanupItem, index: DiskIndex, now: Date = Date(),
                         monitored: Bool = false) -> CleanupReview? {
        let key = Key(index:index.url,path:item.id)
        guard let record = records[key] else { return nil }
        guard Self.matches(record.item,item) else {
            remove(key)
            return nil
        }
        if record.valid(at:now) { return record.review }
        if monitored, now >= record.checked, CleanupHistory.canDisplay(record.review,for:item,now:now) {
            return record.review.forDisplayOnly
        }
        remove(key)
        return nil
    }

    private mutating func remove(_ key: Key) {
        guard records.removeValue(forKey:key) != nil else { return }
        var path = key.path.lowercased()
        branches[path]?.exact.remove(key)
        while branches[path]?.isEmpty == true {
            branches.removeValue(forKey:path)
            if path == "/" { break }
            let parent = parentDir(path)
            branches[parent]?.children.remove(path)
            path = parent
        }
    }

    mutating func clear() { records.removeAll(); branches.removeAll() }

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
        "settings.gradle", "build.gradle", "settings.gradle.kts", "build.gradle.kts", "cmakelists.txt",
        "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb"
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
        let changed = Set(paths.filter { $0.hasPrefix("/") }.map(Self.affectedRoot))
        // A file change invalidates its reviewed ancestors, never siblings.
        // Visit shared parents only once even in a large burst.
        var removed = Set<String>()
        var ancestors = Set<String>()
        for path in changed {
            var cursor = path
            while cursor != "/" {
                cursor = parentDir(cursor)
                guard ancestors.insert(cursor).inserted else { break }
                if let branch = branches[cursor] {
                    for key in branch.exact where key.index == index.url { removed.insert(key.path) }
                }
            }
        }
        // A folder or marker change also covers every cached descendant.
        // Nested event roots are already queued, so never enqueue them twice.
        var pending = Array(changed)
        while let path = pending.popLast() {
            guard let branch = branches[path] else { continue }
            for key in branch.exact where key.index == index.url { removed.insert(key.path) }
            for child in branch.children where !changed.contains(child) { pending.append(child) }
        }
        for path in removed { remove(Key(index:index.url,path:path)) }
        return removed
    }
}
