import Foundation

/// A local permission check or a small worktree marker read can wait inside
/// the kernel for a user decision. Give up on that result, never on the check.
/// Only read-only operations belong here. No deferred operation can move data.
final class CleanupAccess: @unchecked Sendable {
    static let shared = CleanupAccess()
    private let lock = NSLock()
    private var waiting = [UUID:String]()
    private var overdue = Set<UUID>()
    private let timeout: DispatchTimeInterval
    private let limit: Int
    private let home = FileManager.default.homeDirectoryForCurrentUser.path + "/"

    init(timeout: DispatchTimeInterval = .seconds(2), limit: Int = 6) {
        self.timeout = timeout
        self.limit = limit
    }

    private final class Reply<T>: @unchecked Sendable {
        let ready = DispatchSemaphore(value:0)
        var value: T?
    }

    private func scope(_ path: String) -> String {
        if path.hasPrefix(home) {
            return home + path.dropFirst(home.count).prefix { $0 != "/" }
        }
        return "/" + path.split(separator:"/").prefix(2).joined(separator:"/")
    }

    func read<T: Sendable>(_ path: String, _ operation: @escaping @Sendable () -> T) -> T? {
        let key = scope(path), id = UUID()
        lock.lock()
        guard waiting.count < limit, !overdue.contains(where:{ waiting[$0] == key }) else {
            lock.unlock()
            return nil
        }
        waiting[id] = key
        lock.unlock()

        // The semaphore publishes the value only to this invocation. A late
        // answer cannot satisfy a later review or authorize a different path.
        let reply = Reply<T>()
        DispatchQueue.global(qos:.utility).async { [self] in
            reply.value = operation()
            lock.lock()
            waiting.removeValue(forKey:id)
            overdue.remove(id)
            lock.unlock()
            reply.ready.signal()
        }
        guard reply.ready.wait(timeout:.now() + timeout) == .success else {
            lock.lock()
            if waiting[id] != nil { overdue.insert(id) }
            lock.unlock()
            return nil
        }
        return reply.value
    }
}
