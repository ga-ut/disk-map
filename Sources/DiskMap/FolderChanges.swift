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

// Live monitoring delivers on the main queue. A one-shot history reader can
// use its own serial queue, including changes made by the current process.
final class FolderMonitor {
    private final class Context {
        let root: String
        let watchedRoot: String
        let exclusions: Set<String>
        let receive: ([(String, UInt64)], UInt64?) -> Void
        let historyDone: (() -> Void)?
        init(_ index: DiskIndex, historyDone: (() -> Void)?, receive: @escaping ([(String, UInt64)], UInt64?) -> Void) {
            root = index.root
            // Foundation can abbreviate /private/tmp to /tmp. FSEvents uses
            // the physical prefix, including for vanished paths.
            if let raw = realpath(index.root, nil) {
                watchedRoot = String(cString: raw)
                free(raw)
            } else { watchedRoot = index.root }
            var excluded = root == "/" ? StartupScan.exclusions() : []
            excluded.insert(index.directory.path)
            exclusions = excluded
            self.receive = receive
            self.historyDone = historyDone
        }

        func deliver(_ count: Int, _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                     _ ids: UnsafePointer<FSEventStreamEventId>) {
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let lostFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                                   kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped |
                                   kFSEventStreamEventFlagRootChanged)
            var lost: UInt64?
            var complete = false
            var batch = [(String, UInt64)]()
            for i in 0..<count {
                if flags[i] & lostFlags != 0 { lost = ids[i]; continue }
                if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { complete = true; continue }
                var path = String(cString: names[i])
                if !root.hasPrefix("/System/Volumes/Data"), path.hasPrefix("/System/Volumes/Data/") {
                    path.removeFirst("/System/Volumes/Data".count)
                }
                if watchedRoot != root, DiskIndex.contained(path, in: watchedRoot) {
                    path = root + String(path.dropFirst(watchedRoot.count))
                }
                guard DiskIndex.contained(path, in: root),
                      !exclusions.contains(where: { DiskIndex.contained(path, in: $0) }) else { continue }
                batch.append((path, ids[i]))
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
            }, &context, [box.watchedRoot] as CFArray, since, 0.8, flags)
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
