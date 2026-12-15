import CoreServices
import Foundation
import FSQScan

// File events are hints. Keep the last known map until a refresh commits.
struct FolderChanges {
    private(set) var pending = [String: FSEventStreamEventId]()
    private(set) var uncertain = false
    private var lostAt: FSEventStreamEventId = 0
    var isEmpty: Bool { pending.isEmpty && !uncertain }

    mutating func add(_ path: String, id: FSEventStreamEventId) {
        if pending.count >= 2048 && pending[path] == nil {
            overflow(id)
        } else {
            pending[path] = max(id, pending[path] ?? 0)
        }
    }

    mutating func overflow(_ id: FSEventStreamEventId) {
        uncertain = true; lostAt = max(lostAt, id)
    }

    mutating func acknowledge(_ path: String, through id: FSEventStreamEventId, full: Bool) {
        pending = pending.filter { $0.value > id || !DiskIndex.contained($0.key, in: path) }
        if full && lostAt <= id { uncertain = false; lostAt = 0 }
    }

    func affectedChildren(of path: String) -> Set<String> {
        var names = Set<String>()
        for key in pending.keys where key != path && DiskIndex.contained(key, in: path) {
            if let first = key.dropFirst(path.count).split(separator: "/", maxSplits: 1).first {
                names.insert(String(first))
            }
        }
        return names
    }
}

// Each stream normalizes batches on the caller's serial queue. A one-shot
// history reader includes changes made by the current process.
final class FolderMonitor {
    // Live and replay must agree on which part of the index may be stale.
    struct Scope {
        let root: String
        let watchedRoot: String
        let exclusions: Set<String>

        enum Event: Equatable {
            case change(String), ignored, lost, historyDone
        }

        private static let lossFlags = UInt32(kFSEventStreamEventFlagUserDropped |
                                              kFSEventStreamEventFlagKernelDropped |
                                              kFSEventStreamEventFlagEventIdsWrapped |
                                              kFSEventStreamEventFlagRootChanged)

        func event(_ rawPath: @autoclosure () -> String?, flags: FSEventStreamEventFlags) -> Event {
            // A stream-wide gap takes precedence even if its path is excluded.
            if flags & Self.lossFlags != 0 { return .lost }
            if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { return .historyDone }
            guard var path = rawPath(), path.hasPrefix("/") else { return .lost }
            while path != "/" && path.hasSuffix("/") { path.removeLast() }
            let recursive = flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
            let data = "/System/Volumes/Data"
            // A plain mount-point event isn't a change to the entire startup
            // tree. A recursive notice at Data does cover its firmlinked paths.
            if path.hasPrefix(data + "/") || (recursive && path == data), !DiskIndex.contained(root, in: data) {
                path = path == data ? "/" : String(path.dropFirst(data.count))
            }
            if watchedRoot != root, DiskIndex.contained(path, in: watchedRoot) {
                path = root + String(path.dropFirst(watchedRoot.count))
            }
            // MustScanSubDirs alone means a coalesced subtree. Both the review
            // cache and a map refresh already handle descendants recursively.
            // Clamp a coalesced ancestor to the watched tree, never above it.
            if recursive {
                guard !path.contains("//"), !path.split(separator:"/").contains(where:{ $0 == "." || $0 == ".." })
                else { return .lost }
                if DiskIndex.contained(root, in: path) || DiskIndex.contained(watchedRoot, in: path) {
                    path = root
                }
            }
            guard DiskIndex.contained(path, in: root),
                  !exclusions.contains(where: { DiskIndex.contained(path, in: $0) }) else { return .ignored }
            return .change(path)
        }
    }

    private final class Context {
        let scope: Scope
        let receive: ([(String, UInt64)], UInt64?) -> Void
        let historyDone: (() -> Void)?
        init(_ index: DiskIndex, historyDone: (() -> Void)?, receive: @escaping ([(String, UInt64)], UInt64?) -> Void) {
            let watchedRoot: String
            // Foundation can abbreviate /private/tmp to /tmp. FSEvents uses
            // the physical prefix, including for vanished paths.
            if let raw = realpath(index.root, nil) {
                watchedRoot = String(cString: raw)
                free(raw)
            } else { watchedRoot = index.root }
            var excluded = index.root == "/" ? StartupScan.exclusions() : []
            excluded.insert(index.directory.path)
            scope = Scope(root:index.root, watchedRoot:watchedRoot, exclusions:excluded)
            self.receive = receive
            self.historyDone = historyDone
        }

        func deliver(_ count: Int, _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                     _ ids: UnsafePointer<FSEventStreamEventId>) {
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var lost: UInt64?
            var complete = false
            var batch = [(String, UInt64)]()
            for i in 0..<count {
                switch scope.event(String(validatingUTF8:names[i]), flags:flags[i]) {
                case .lost: lost = max(lost ?? 0, ids[i])
                case .historyDone: complete = true
                case .ignored: continue
                case .change(let path): batch.append((path, ids[i]))
                }
            }
            if !batch.isEmpty || lost != nil { receive(batch, lost) }
            if complete { historyDone?() }
        }
    }

    private let stream: FSEventStreamRef

    init?(_ index: DiskIndex, since: UInt64, queue: DispatchQueue = .main, historyDone: (() -> Void)? = nil,
          receive: @escaping ([(String, UInt64)], UInt64?) -> Void) {
        let box = Context(index, historyDone: historyDone, receive: receive)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                          retain: { UnsafeRawPointer(Unmanaged<Context>.fromOpaque($0!).retain().toOpaque()) },
                                          release: { Unmanaged<Context>.fromOpaque($0!).release() }, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot |
                           (historyDone == nil ? kFSEventStreamCreateFlagIgnoreSelf : 0))
        let created = withExtendedLifetime(box) {
            FSEventStreamCreate(nil, { _, context, count, paths, flags, ids in
                guard let context else { return }
                Unmanaged<Context>.fromOpaque(context).takeUnretainedValue().deliver(count, paths, flags, ids)
            }, &context, [box.scope.watchedRoot] as CFArray, since, 0.8, flags)
        }
        guard let created else { return nil }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created)
            return nil
        }
        stream = created
    }

    deinit {
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
    }
}
