import CoreServices
import CryptoKit
import Darwin
import Foundation
import FSQScan

/// A best-effort cache of inspection results, never an instruction to move a file.
/// The caller takes its checkpoint before inspecting (or restoring) any item.
/// Saving a partial batch must not advance it past earlier inspections.
struct CleanupHistory {
    static let suffix = ".cleanup"
    private static let maxBytes = 16 * 1024 * 1024
    private static let maxRecords = 40_000
    private static let day: TimeInterval = 86_400
    private let index: DiskIndex
    private var name: String { index.url.lastPathComponent + Self.suffix }
    var exists: Bool { FileManager.default.fileExists(atPath:index.directory.appendingPathComponent(name).path) }

    static func checkpoint() -> UInt64 { FSEventsGetCurrentEventId() }

    // A live, continuously monitored session can keep showing a stable
    // classification under the same age and category limits as disk history.
    static func canDisplay(_ review: CleanupReview, for item: CleanupItem, now: Date) -> Bool {
        Entry.eligible(item,risk:review.assessment.risk,modified:review.modified,
                       inspected:review.inspectedAt,now:now)
    }

    // A nil result indicates an incomplete or unavailable history.
    typealias Replay = (DiskIndex, UInt64) async -> Set<String>?
    private let replay: Replay
    init(index: DiskIndex, replay: @escaping Replay = CleanupHistory.changes) {
        self.index = index
        self.replay = replay
    }

    private struct Snapshot: Codable {
        let version: Int
        let index: String
        let since: UInt64
        let entries: [Entry]
    }

    private struct Entry: Codable {
        let pathHash: Data
        let identity: Data
        let risk: String
        let reason: String
        let modified: Date?
        let inspectedAt: Date
        let batchEligible: Bool?
        let signature: Data?

        // Neither paths nor the live lsof snapshot are written to the sidecar.
        static func pathKey(_ item: CleanupItem) -> Data { Data(SHA256.hash(data:Data(item.id.utf8))) }

        static func key(_ item: CleanupItem) -> Data {
            let e = item.entry
            let fields = [item.id, item.category.rawValue, item.project ?? "", String(e.kind),
                          String(e.device), String(e.inode), String(item.bytes), String(item.files)]
            return Data(SHA256.hash(data:Data(fields.joined(separator:"\0").utf8)))
        }

        static func eligible(_ item: CleanupItem, risk: CleanupRisk, modified: Date?, inspected: Date, now: Date) -> Bool {
            guard item.entry.inode != 0, item.category != .simulator, item.category != .sdk,
                  (0..<day).contains(now.timeIntervalSince(inspected)) else { return false }
            switch risk {
            case .busy, .unknown: return false
            case .candidate: return item.category.buildOutput && item.project != nil && modified != nil
            case .protected: return true
            case .review:
                guard let modified else { return !item.category.buildOutput }
                // A "changed within 24 hours" decision can expire without a file event.
                return inspected.timeIntervalSince(modified) >= day || now.timeIntervalSince(modified) < day
            }
        }

        init?(_ review: CleanupReview, item: CleanupItem, now: Date) {
            let status = review.assessment
            guard Self.eligible(item,risk:status.risk,modified:review.modified,inspected:review.inspectedAt,now:now),
                  status.reason.utf8.count <= 1024 else { return nil }
            pathHash = Self.pathKey(item)
            identity = Self.key(item)
            if status.risk == .candidate {
                guard let permit = review.permit, permit.signature.count == 32,
                      Self.key(permit.item) == identity else { return nil }
                signature = permit.signature
            } else { signature = nil }
            risk = status.risk.rawValue
            reason = status.reason
            modified = review.modified
            inspectedAt = review.inspectedAt
            batchEligible = review.batchEligible
        }

        func restore(_ item: CleanupItem, index: DiskIndex, probe: CleanupProbe,
                     changes: Set<String>, now: Date) -> CleanupReview? {
            guard pathHash == Self.pathKey(item), let status = CleanupRisk(rawValue:risk), reason.utf8.count <= 1024,
                  Self.eligible(item,risk:status,modified:modified,inspected:inspectedAt,now:now),
                  !probe.isOpen(item.id), !probe.isOpen(item.project ?? item.id),
                  let live = try? TrashRequest.validate(item.entry,store:index),
                  Double(live.st_ctimespec.tv_sec) + Double(live.st_ctimespec.tv_nsec) / 1e9 <= inspectedAt.timeIntervalSince1970,
                  linkedGitUnchanged(item,root:index.root,changes:changes) else { return nil }
            var review = CleanupReview(assessment:.init(risk:status,reason:reason),modified:modified,
                                       inspectedAt:inspectedAt,batchEligible:batchEligible)
            if status == .candidate {
                guard let signature, signature.count == 32, let modified,
                      now.timeIntervalSince(modified) >= day, CleanupReview.marker(for:item) else { return nil }
                // This is the expected digest for CleanupPermit.validate. The
                // move still requires a fresh inspection and byte-for-byte match.
                review.permit = CleanupPermit(item:item,signature:signature)
            }
            return review
        }

        // A linked worktree's Git index can change outside the project itself.
        private func linkedGitUnchanged(_ item: CleanupItem, root: String, changes: Set<String>) -> Bool {
            guard let project = item.project else { return true }
            let marker = joinPath(project,".git")
            var st = stat()
            guard lstat(marker,&st) == 0 else { return false }
            if st.st_mode & S_IFMT == S_IFDIR { return true }
            guard st.st_mode & S_IFMT == S_IFREG else { return false }
            let admin = CleanupCatalog.repositoryKey(project,linked:true)
            guard admin != marker, baseName(admin) == ".git", DiskIndex.contained(admin,in:root) else { return false }
            var cursor = parentDir(admin).lowercased()
            while !changes.contains(cursor) {
                if cursor == "/" { return true }
                cursor = parentDir(cursor)
            }
            return false
        }
    }

    func restore(items: [CleanupItem], probe: CleanupProbe) async -> [String:CleanupReview] {
        guard !Task.isCancelled, !items.isEmpty, let snapshot = read(), snapshot.version == 1,
              snapshot.index == index.url.lastPathComponent, snapshot.since > 0, snapshot.since <= Self.checkpoint(),
              (1...Self.maxRecords).contains(snapshot.entries.count),
              let paths = await replay(index,snapshot.since), !Task.isCancelled else { return [:] }
        let now = Date()
        var entries = [Data:Entry]()
        for entry in snapshot.entries {
            guard entries.updateValue(entry,forKey:entry.identity) == nil else { return [:] }
        }
        var cache = CleanupReviewCache(capacity:Self.maxRecords)
        var result = [String:CleanupReview]()
        let changes = Set(paths.map(CleanupReviewCache.affectedRoot))
        for item in items {
            if Task.isCancelled { return [:] }
            guard let entry = entries[Entry.key(item)],
                  let review = entry.restore(item,index:index,probe:probe,changes:changes,now:now) else { continue }
            cache.store(review,for:item,index:index,now:now)
            result[item.id] = review
        }
        for path in cache.invalidate(paths:Array(paths),index:index) { result.removeValue(forKey:path) }
        return Task.isCancelled ? [:] : result
    }

    // Called on the model's serial persistence queue, never on every row update.
    func save(items: [CleanupItem], reviews: [String:CleanupReview], since: UInt64, scope: String? = nil) {
        guard since > 0, since <= Self.checkpoint(), !Task.isCancelled else { return }
        let now = Date()
        var entries = [Entry]()
        for item in items {
            guard DiskIndex.contained(item.id,in:index.root), let review = reviews[item.id],
                  let entry = Entry(review,item:item,now:now) else { continue }
            entries.append(entry)
            if entries.count == Self.maxRecords { break }
        }
        // A restart may begin in a small subfolder. Its first partial save
        // must not evict unvisited projects, nor vouch for their freshness.
        // Even an uncacheable fresh review shadows the same path in history.
        var start = since
        if let scope, scope != index.root, DiskIndex.contained(scope,in:index.root),
           entries.count < Self.maxRecords, let old = read(), old.version == 1,
           old.index == index.url.lastPathComponent, old.since > 0, old.since <= Self.checkpoint(),
           old.entries.count <= Self.maxRecords {
            var seen = Set(items.map(Entry.pathKey))
            for entry in old.entries where (0..<Self.day).contains(now.timeIntervalSince(entry.inspectedAt)) {
                guard seen.insert(entry.pathHash).inserted else { continue }
                start = min(start,old.since)
                entries.append(entry)
                if entries.count == Self.maxRecords { break }
            }
        }
        let snapshot = Snapshot(version:1,index:index.url.lastPathComponent,since:start,entries:entries)
        guard let bytes = try? PropertyListEncoder().encode(snapshot), bytes.count <= Self.maxBytes else { return }
        let dir = open(index.directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard dir >= 0 else { return }
        defer { close(dir) }
        var info = stat()
        guard fstatat(dir,index.url.lastPathComponent,&info,AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return }
        if fstatat(dir,name,&info,AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return }
        } else if errno != ENOENT { return }
        let tmp = UUID().uuidString + Self.suffix
        let fd = openat(dir,tmp,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0 else { return }
        defer { close(fd); unlinkat(dir,tmp,0) }
        do {
            try FileHandle(fileDescriptor:fd,closeOnDealloc:false).write(contentsOf:bytes)
            guard !Task.isCancelled else { return }
            _ = renameat(dir,tmp,dir,name)
        } catch { return }
    }

    private func read() -> Snapshot? {
        let dir = open(index.directory.path,O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        let fd = openat(dir,name,O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_uid == getuid(), info.st_nlink == 1, (1...Self.maxBytes).contains(Int(info.st_size)),
              let data = try? FileHandle(fileDescriptor:fd,closeOnDealloc:false).read(upToCount:Int(info.st_size)),
              data.count == info.st_size else { return nil }
        return try? PropertyListDecoder().decode(Snapshot.self,from:data)
    }

    // HistoryDone, not the first callback, is the boundary between historical
    // changes and the live monitor already installed by Explorer.
    private static func changes(_ index: DiskIndex, since: UInt64) async -> Set<String>? {
        let (stream, end) = AsyncStream<Set<String>>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let queue = DispatchQueue(label:"com.ga-ut.fsq.diskmap.cleanup.history",qos:.utility)
        // Stream creation itself can wait for macOS privacy checks. Include
        // that time in the same timeout as journal replay.
        final class ReplayStream: @unchecked Sendable {
            var monitor: FolderMonitor? // accessed only on the serial queue
        }
        let lifetime = ReplayStream()
        queue.async {
            var paths = Set<String>(), bytes = 0
            lifetime.monitor = FolderMonitor(index,since:since,queue:queue,historyDone:{
                end.yield(paths)
                end.finish()
            },receive:{ events, lost in
                guard lost == nil else { end.finish(); return }
                for (path,_) in events where paths.insert(path).inserted {
                    bytes += path.utf8.count
                    if paths.count > 65_536 || bytes > 8 * 1024 * 1024 { end.finish(); return }
                }
            })
            if lifetime.monitor == nil { end.finish() }
        }
        let timeout = Task {
            try await Task.sleep(nanoseconds:5_000_000_000)
            end.finish()
        }
        defer { timeout.cancel(); queue.async { lifetime.monitor = nil } }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}
