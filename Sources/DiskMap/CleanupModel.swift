import Foundation
import FSQScan

/// One session per explorer. Closing the sheet does not stop the finite queue.
/// A review speeds up presentation only. Moving always runs CleanupPermit.validate.
@MainActor
final class CleanupModel: ObservableObject {
    @Published private(set) var catalog: CleanupCatalog?
    @Published private(set) var reviews = [String:CleanupReview]()
    // Never used to move a folder, persist a permit or decide what to skip.
    // Keep the last result on screen until a replacement actually arrives.
    @Published private(set) var previous = [String:CleanupReview]()
    @Published private(set) var nextExpiry: Date?

    func displayedReview(_ item: CleanupItem) -> CleanupReview? {
        reviews[item.id] ?? previous[item.id]
    }

    func isCandidate(_ item: CleanupItem) -> Bool {
        displayedReview(item)?.assessment.risk == .candidate
    }

    func stillApproved(_ permit: CleanupPermit, in index: DiskIndex, now: Date = Date()) -> Bool {
        let item = permit.item
        guard store?.url == index.url, DiskIndex.contained(item.id,in:scope),
              let deadline = cache.permitDeadline(item.id,index:index), now < deadline,
              let live = reviews[item.id], CleanupPlan.eligible(item,review:live) else { return false }
        return live.permit?.signature == permit.signature
    }
    @Published var issue: String?
    @Published private(set) var progress: String?
    @Published private(set) var restored = Set<String>()
    @Published private(set) var movedCount = 0
    @Published private(set) var movedBytes: Int64 = 0
    @Published private(set) var loading = false
    @Published private(set) var paused = false
    var totalCount: Int { catalog?.items.count ?? 0 }
    var completedCount: Int { reviews.count }
    // Revocation moves a record to previous. It doesn't undo an inspection.
    var recordedCount: Int { min(totalCount,completedCount + previous.count) }
    private(set) var recheckTotal = 0
    private(set) var rechecked = 0
    var progressText: String {
        if recheckTotal > 0 { return "재확인 중  \(rechecked.formatted()) / \(recheckTotal.formatted())개" }
        return "검사 중  \(recordedCount.formatted()) / \(totalCount.formatted())개"
    }
    var remainingCount: Int { max(0,totalCount - completedCount) }
    private(set) var catalogReads = 0

    private var cache = CleanupReviewCache(capacity:40_000)
    private var read: Task<Void,Never>?
    private var job: Task<Void,Never>?
    private var retiring: Task<Void,Never>?
    private var scheduled: Task<Void,Never>?
    private var retry: Task<Void,Never>?
    private var changedRows = Set<String>()
    private var retried = Set<String>()
    private var invalid = Set<String>()
    private var pending = [CleanupItem]() // reverse priority, popLast is O(1)
    private var active = [String:CleanupItem]()
    private var buffered = [String:CleanupReview]()
    private var lastPublication: TimeInterval = 0
    private var readID = UUID()
    private var passID = UUID()
    private var scope = ""
    private var store: DiskIndex?
    private var visible = false
    private var monitored = false
    private var startupRecoveryUntil: TimeInterval = 0
    private var needsReload = false
    private var refreshing = false
    private var removedPath: String?

    private let persist: Bool
    private nonisolated static let writer = DispatchQueue(label:"com.ga-ut.fsq.diskmap.reviews",qos:.utility)
    private var checkpoint: UInt64?
    private var restoredHistory = false
    private var replayChanges = Set<String>()
    private var historyDirty = false
    private var lastWrite: TimeInterval = 0
    private let capture: (() throws -> CleanupProbe)?
    typealias Inspector = (CleanupItem, DiskIndex, CleanupProbe, [String:SimulatorState]) throws -> CleanupReview
    private let inspect: Inspector

    init(persist: Bool = true, capture: (() throws -> CleanupProbe)? = nil,
         inspect: @escaping Inspector = CleanupReview.inspect) {
        self.persist = persist
        self.capture = capture
        self.inspect = inspect
    }

    deinit { read?.cancel(); job?.cancel(); scheduled?.cancel(); retry?.cancel() }

    func open(_ index: DiskIndex, scope: String, monitored: Bool = false, guided: Bool = false) {
        if store?.url != index.url { detach() }
        if !visible || self.scope != scope {
            startupRecoveryUntil = guided ? ProcessInfo.processInfo.systemUptime + 8 : 0
        }
        visible = true
        self.monitored = monitored
        if self.scope != scope {
            stopJobs()
            restoredHistory = false
            retried = []; refreshing = false
            catalog = nil; reviews = [:]; previous = [:]; restored = []; nextExpiry = nil
            movedCount = 0; movedBytes = 0; removedPath = nil
            self.scope = scope
            store = index
        }
        // A second sheet appearance must not restart a pass the user left running.
        if loading || refreshing { return }
        if job != nil && !needsReload { expire(); restored = Set(reviews.keys); return }
        cancelRetry()
        retried = []
        // Only a committed index update changes the catalog. An expired
        // permission doesn't require classifying the entire disk again.
        if let catalog, !needsReload {
            // Preserve stable results before the shorter memory TTL removes
            // them. Volatile rows (busy or unknown) always need new checks.
            save(force:true)
            let prior = reviews
            restore(catalog,index:index)
            if persist && prior.contains(where: { id, review in
                reviews[id] == nil && ![CleanupRisk.busy,.unknown].contains(review.assessment.risk)
            }) { restoredHistory = false }
            startMissing()
        } else {
            // The live memory TTL may be shorter than persisted inspection
            // history. Replay changes and probe open files before using it.
            if persist && restoredHistory {
                save(force:true)
                restoredHistory = false
            }
            load()
        }
    }

    func close() {
        visible = false
        startupRecoveryUntil = 0
        scheduled?.cancel(); scheduled = nil
        save(force:true)
    }

    func flushForExit() {
        guard persist else { return }
        publish(force:true)
        let done = DispatchSemaphore(value:0)
        Self.writer.async { done.signal() }
        _ = done.wait(timeout:.now() + 1)
    }

    func detach() {
        stopJobs()
        visible = false; paused = false; needsReload = false; refreshing = false
        store = nil; scope = ""; catalog = nil; issue = nil
        reviews = [:]; previous = [:]; restored = []; nextExpiry = nil; cache.clear()
        checkpoint = nil; restoredHistory = false; replayChanges = []
        lastWrite = 0; historyDirty = false
    }

    private func stopJobs() {
        stopPass()
        readID = UUID()
        read?.cancel(); read = nil; loading = false
    }

    private func restore(_ catalog: CleanupCatalog, index: DiskIndex, replacing old: CleanupCatalog? = nil) {
        var saved = [String:CleanupReview]()
        let now = Date()
        var earliest: Date?
        let oldItems = old.map { Dictionary(uniqueKeysWithValues:$0.items.map { ($0.id,$0) }) }
        var waiting = [String:CleanupReview]()
        for item in catalog.items {
            if let review = cache.lookup(item,index:index,now:now,monitored:monitored) {
                saved[item.id] = review
                if review.permit != nil, let deadline = cache.permitDeadline(item.id,index:index) {
                    earliest = min(earliest ?? deadline,deadline)
                }
            } else if let review = displayedReview(item),
                      oldItems == nil || oldItems?[item.id].map({ CleanupReviewCache.matches($0,item) }) == true {
                waiting[item.id] = review.forDisplayOnly
            }
        }
        nextExpiry = earliest
        previous = waiting
        reviews = saved
        restored = Set(saved.keys)
    }

    private func trackExpiry(_ path: String, index: DiskIndex) {
        if let deadline = cache.permitDeadline(path,index:index), deadline < (nextExpiry ?? .distantFuture) {
            nextExpiry = deadline
        }
    }

    // Expiry affects the action, not the classification or persisted digest.
    // Observe the earliest deadline and publish one update for a whole batch.
    func expire(now: Date = Date()) {
        guard visible, let store, let deadline = nextExpiry, deadline <= now else { return }
        var earliest: Date?
        var updated = reviews
        for (path,review) in reviews where review.permit != nil {
            if let end = cache.permitDeadline(path,index:store), end > now {
                earliest = min(earliest ?? end,end)
            } else {
                updated[path] = review.forDisplayOnly
            }
        }
        nextExpiry = earliest
        reviews = updated
    }

    private func load(replacing item: CleanupItem? = nil) {
        guard let store else { return }
        stopJobs()
        let token = readID, scope = self.scope, old = catalog
        issue = nil; loading = true; needsReload = true
        if item == nil { catalogReads += 1 }
        read = Task { [weak self] in
            let task = Task.detached(priority:.userInitiated) {
                if let item, let old, let patch = try old.refreshing(item,in:store) { return (patch,true) }
                return try (CleanupCatalog.load(store,scope:scope,cancelled:{ Task.isCancelled }),false)
            }
            do {
                let (catalog,patched) = try await withTaskCancellationHandler(operation:{ try await task.value },
                                                                          onCancel:{ task.cancel() })
                guard let self, token == self.readID, !Task.isCancelled else { return }
                if item != nil && !patched { self.catalogReads += 1 }
                self.loading = false
                self.needsReload = false
                self.catalog = catalog
                self.restore(catalog,index:store,replacing:old)
                self.startMissing(first:item?.id)
            } catch {
                guard let self, token == self.readID, !Task.isCancelled else { return }
                self.loading = false
                self.issue = error.localizedDescription
            }
        }
    }

    private func stopPass() {
        scheduled?.cancel(); scheduled = nil
        cancelRetry()
        passID = UUID()
        if let job { job.cancel(); retiring = job }
        job = nil; active = [:]; pending = []; invalid = []
        publish(force:true)
        recheckTotal = 0; rechecked = 0
        progress = nil
    }

    func cancel() {
        paused = true
        stopPass()
    }

    func resume() {
        paused = false
        retried = []
        if !loading && needsReload { load() }
        else if job == nil { startMissing() }
        else if let catalog { prioritize(catalog.items,force:false) }
    }

    func pauseForRefresh() { refreshing = true; stopPass() }

    func refreshInterrupted() {
        guard refreshing else { return }
        refreshing = false
        startMissing()
    }

    // Take a fixed snapshot of unfinished items. Never rediscover expired or
    // changing rows in a loop, even in a continuously active project.
    private func startMissing(first: String? = nil) {
        guard !paused, !loading, job == nil, let catalog else { return }
        cancelRetry()
        pending = catalog.items.reversed().filter { reviews[$0.id] == nil }
        if let first, let position = pending.firstIndex(where:{ $0.id == first }) {
            let item = pending.remove(at:position)
            pending.append(item)
        }
        start()
    }

    func focus(_ items: [CleanupItem]) {
        guard visible, !loading, !paused, !pending.isEmpty else { return }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:250_000_000) } catch { return }
            guard let self, self.visible, !self.paused, !Task.isCancelled else { return }
            self.prioritize(items,force:false)
        }
    }

    func check(_ items: [CleanupItem]) {
        scheduled?.cancel()
        prioritize(items,force:true)
    }

    // Prioritize a search result or an explicit recheck without losing other
    // work, interrupting children, or queuing a second copy of an active row.
    private func prioritize(_ items: [CleanupItem], force: Bool) {
        guard let store, let catalog, visible, !loading, !refreshing, !items.isEmpty else { return }
        let requested = Set(items.map(\.id))
        if !force {
            // Searching and expanding can only reorder work already queued.
            let selected = pending.filter { requested.contains($0.id) }
            guard !selected.isEmpty else { return }
            pending.removeAll { requested.contains($0.id) }
            pending.append(contentsOf:selected)
            return
        }
        let selected = catalog.items.filter { requested.contains($0.id) && active[$0.id] == nil }
        guard !selected.isEmpty else { return }
        let paths = selected.map(\.id)
        if job != nil && recheckTotal > 0 {
            let queued = Set(pending.map(\.id))
            recheckTotal += paths.filter { !queued.contains($0) }.count
        }
        changedRows.subtract(paths)
        if !restoredHistory { replayChanges.formUnion(paths) }
        discard(cache.invalidate(paths:paths,index:store).union(paths))
        pending.removeAll { requested.contains($0.id) }
        pending.append(contentsOf:selected.reversed())
        start()
    }

    private func start() {
        guard job == nil, let store, !pending.isEmpty else { return }
        recheckTotal = pending.allSatisfy { self.previous[$0.id] != nil || retried.contains($0.id) } ? pending.count : 0
        rechecked = 0
        let retiringJob = retiring
        retiring = nil
        let token = passID, inspect = self.inspect
        let capture = self.capture ?? { try CleanupProbe.capture(watchedRoot:store.root) }
        let restore = persist && !restoredHistory ? pending : []
        if persist && checkpoint == nil { checkpoint = CleanupHistory.checkpoint() }
        issue = nil; progress = "열린 파일 확인 중…"
        lastPublication = 0
        job = Task.detached(priority:.utility) { [weak self] in
            // A cancelled git subprocess or probe can take a moment to exit.
            // Joining it keeps the two-worker bound across rapid restarts.
            await retiringJob?.value
            do {
                try Task.checkCancellation()
                var probe = try capture()
                var capturedAt = ProcessInfo.processInfo.systemUptime
                if !restore.isEmpty {
                    let history = CleanupHistory(index:store)
                    await withCheckedContinuation { waiting in
                        Self.writer.async { waiting.resume() }
                    }
                    try Task.checkCancellation()
                    let exists = history.exists
                    if exists { await self?.beginReplay(token) }
                    let saved = exists ? await history.restore(items:restore,probe:probe) : [:]
                    try Task.checkCancellation()
                    await self?.accept(saved,items:restore,token:token)
                }
                var sims: [String:SimulatorState]?
                try await withThrowingTaskGroup(of:(CleanupItem,CleanupReview).self) { group in
                    var running = 0
                    while true {
                        try Task.checkCancellation()
                        while running < 2, let item = await self?.take(token) {
                            try Task.checkCancellation()
                            if ProcessInfo.processInfo.systemUptime - capturedAt >= 30 {
                                probe = try capture()
                                capturedAt = ProcessInfo.processInfo.systemUptime
                                sims = nil
                            }
                            if item.category == .simulator && sims == nil {
                                sims = (try? SimulatorState.devices()) ?? [:]
                            }
                            running += 1
                            group.addTask { [probe,sims] in
                                try Task.checkCancellation()
                                do { return (item,try inspect(item,store,probe,sims ?? [:])) }
                                catch is CancellationError { throw CancellationError() }
                                catch { return (item,CleanupReview(assessment:.init(risk:.unknown,reason:error.localizedDescription))) }
                            }
                        }
                        guard let (item,result) = try await group.next() else { break }
                        running -= 1
                        try Task.checkCancellation()
                        await self?.record(result,item:item,token:token)
                    }
                }
                await self?.finish(token,failed:false)
            } catch {
                if !Task.isCancelled { await self?.finish(token,failed:true) }
            }
        }
    }

    private func beginReplay(_ token: UUID) {
        if token == passID { progress = "이전 검사 결과 확인 중…" }
    }

    private func accept(_ saved: [String:CleanupReview], items: [CleanupItem], token: UUID) {
        guard token == passID, let store, !restoredHistory else { return }
        restoredHistory = true
        defer {
            replayChanges = []
            progress = progressText
        }
        guard !saved.isEmpty else { return }
        for item in items {
            if let review = saved[item.id] { cache.store(review,for:item,index:store) }
        }
        // A file may have changed while history was replaying off the main actor.
        let removed = cache.invalidate(paths:Array(replayChanges),index:store)
        let valid = saved.filter { !removed.contains($0.key) }
        for (path,review) in valid where review.permit != nil { trackExpiry(path,index:store) }
        if !previous.isEmpty { previous = previous.filter { valid[$0.key] == nil } }
        reviews.merge(valid) { current,_ in current }
        restored.formUnion(valid.keys)
        pending.removeAll { valid[$0.id] != nil }
    }

    private func take(_ token: UUID) -> CleanupItem? {
        guard token == passID, let item = pending.popLast() else { return nil }
        active[item.id] = item
        return item
    }

    private func record(_ result: CleanupReview, item: CleanupItem, token: UUID) {
        guard token == passID, let store, active.removeValue(forKey:item.id) != nil else { return }
        if recheckTotal > 0 { rechecked += 1 }
        guard invalid.remove(item.id) == nil else { return }
        cache.store(result,for:item,index:store)
        if result.permit != nil { trackExpiry(item.id,index:store) }
        historyDirty = true
        buffered[item.id] = result
        publish(force:false)
    }

    // Publishing a row invalidates list filtering and totals. Coalesce fast
    // inspections while promptly displaying the first and last results.
    private func publish(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if !buffered.isEmpty && (force || now - lastPublication >= (visible ? 0.35 : 0.75)) {
            if !previous.isEmpty {
                var waiting = previous
                for path in buffered.keys { waiting.removeValue(forKey:path) }
                previous = waiting
            }
            reviews.merge(buffered) { _,new in new }
            buffered.removeAll(keepingCapacity:true)
            lastPublication = now
            progress = progressText
        }
        save(force:force)
    }

    private func save(force: Bool, entireIndex: Bool = false) {
        guard persist, restoredHistory, historyDirty, let store, let checkpoint else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastWrite >= 15 else { return }
        lastWrite = now; historyDirty = false
        let savedScope = entireIndex ? store.root : scope
        Self.writer.async { [cache] in cache.save(index:store,since:checkpoint,scope:savedScope) }
    }

    private func finish(_ token: UUID, failed: Bool) {
        guard token == passID else { return }
        publish(force:true)
        recheckTotal = 0; rechecked = 0
        active = [:]; invalid = []; job = nil; progress = nil
        if failed {
            issue = "열린 파일을 확인할 수 없습니다. 잠시 후 다시 검사하세요."
            pending = []; cancelRetry()
        } else {
            // A priority request may have arrived just as the queue drained.
            start()
            scheduleRetry()
        }
    }

    private func discard(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        var waiting = previous, current = reviews
        var changed = false
        for path in paths {
            let ready = current.removeValue(forKey:path)
            if let review = buffered.removeValue(forKey:path) ?? ready {
                waiting[path] = review.forDisplayOnly
                changed = true
            }
        }
        if changed {
            previous = waiting
            reviews = current
            restored.subtract(paths)
        }
        historyDirty = true
    }

    func changed(_ paths: [String], index: DiskIndex, lost: Bool = false) {
        guard store?.url == index.url else { return }
        let coversScope = paths.contains { DiskIndex.contained(scope,in:$0) }
        // A new stream may deliver a covering event just after the first
        // results arrive. Always revoke actions. Retry a small fresh set
        // during guided startup, never a restored disk-wide catalog.
        var recover = Set<String>()
        let interrupted: Set<String> = (coversScope || lost) ? changedRows.filter {
            previous[$0] == nil && reviews[$0] == nil && buffered[$0] == nil
        } : []
        if (coversScope || lost), visible, !paused, !refreshing,
           ProcessInfo.processInfo.systemUptime < startupRecoveryUntil {
            recover = Set(reviews.keys).subtracting(restored).union(buffered.keys)
                .union(active.keys).union(changedRows).subtracting(retried)
        }
        if coversScope { cancelRetry() }
        invalidate(paths,index:index,lost:lost,allowRetry:!coversScope)
        if coversScope || lost, !paused, !refreshing, visible || job != nil {
            if recover.count <= 64 { changedRows.formUnion(recover) }
            changedRows.formUnion(interrupted.subtracting(retried))
            // Rebuild actionable suggestions without rereading a whole disk.
            // A display record may prioritize work, never authorize it.
            for (id,review) in previous where review.batchEligible == true &&
                review.assessment.risk == .candidate && !retried.contains(id) {
                changedRows.insert(id)
            }
            for id in active.keys where previous[id] == nil && !retried.contains(id) {
                changedRows.insert(id)
            }
            scheduleRetry()
        }
    }

    private func invalidate(_ paths: [String], index: DiskIndex, lost: Bool = false, allowRetry: Bool = false) {
        guard store?.url == index.url else { return }
        if lost {
            // A real gap makes every action unsafe. Keep display records
            // separate from permits even when a new check is queued.
            cancelRetry()
            let hadCache = cache.count > 0 || !restoredHistory
            discard(Set(reviews.keys).union(buffered.keys))
            cache.clear(); nextExpiry = nil
            invalid.formUnion(active.keys)
            restoredHistory = true; replayChanges = []
            // Future reviews start after this gap. Do not replay a known
            // gap indefinitely on every subsequent launch.
            if persist { checkpoint = CleanupHistory.checkpoint() }
            if hadCache { historyDirty = true; save(force:true,entireIndex:true) }
            return
        } else {
            if !restoredHistory && persist {
                replayChanges.formUnion(paths)
                if replayChanges.count > 4096 {
                    // Too many paths to reconcile with the in-flight disk
                    // restore. Suppress that restore only. We have every live
                    // event and can still invalidate memory selectively.
                    restoredHistory = true
                    replayChanges = []
                }
            }
            guard !paths.isEmpty, cache.count > 0 || !active.isEmpty else { return }
            let removed = cache.invalidate(paths:paths,index:index)
            discard(removed)
            if allowRetry { changedRows.formUnion(removed.filter { reviews[$0] == nil && previous[$0] != nil }) }
            for item in active.values where paths.contains(where:{ CleanupReviewCache.affected(item,by:$0) }) {
                if invalid.insert(item.id).inserted && allowRetry { changedRows.insert(item.id) }
            }
        }
        if allowRetry {
            changedRows.subtract(retried)
            scheduleRetry()
        }
    }

    // One automatic retry per changed row per visit. Multiple writes to a
    // busy build directory must never trigger a continuous inspection loop.
    private func scheduleRetry() {
        guard !changedRows.isEmpty, !paused, !loading, !refreshing, job == nil, retry == nil else { return }
        retry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:700_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            guard self.job == nil, let catalog = self.catalog, !self.paused else { return }
            self.pending = catalog.items.reversed().filter {
                self.changedRows.contains($0.id) && self.reviews[$0.id] == nil
            }
            self.retried.formUnion(self.pending.map(\.id))
            self.changedRows = []
            self.start()
        }
    }

    private func cancelRetry() {
        retry?.cancel(); retry = nil; changedRows = []
    }

    func moved(_ item: CleanupItem, index: DiskIndex) {
        guard store?.url == index.url else { return }
        invalidate([item.id],index:index)
        previous.removeValue(forKey:item.id)
        changedRows.remove(item.id)
        pending.removeAll { $0.id == item.id }
        if let catalog, catalog.items.contains(where:{ $0.id == item.id }) {
            self.catalog = catalog.removing(item)
            removedPath = item.id
            movedCount += 1
            movedBytes += item.bytes
        }
        issue = nil
    }

    func finishBatch(_ moved: [CleanupItem], skipped: [String], index: DiskIndex, indexFailed: Bool) {
        guard store?.url == index.url else { return }
        let paths = Set(moved.map(\.id))
        invalidate(Array(paths) + skipped,index:index)
        changedRows.subtract(paths)
        changedRows.subtract(skipped)
        pending.removeAll { paths.contains($0.id) }
        previous = previous.filter { !paths.contains($0.key) }
        if !moved.isEmpty { catalog = catalog?.removingBatch(moved) }
        if indexFailed { needsReload = true }
        save(force:true)
    }

    func indexChanged(_ path: String, index: DiskIndex) {
        guard store?.url == index.url else { return }
        invalidate([path],index:index)
        if removedPath == path { removedPath = nil; return }
        guard DiskIndex.contained(path,in:scope) || DiskIndex.contained(scope,in:path) else { return }
        needsReload = true
        let interrupted = refreshing
        refreshing = false
        let item = catalog?.items.first(where:{ $0.id == path })
        // When automatic refresh is on, unrelated folders can change often.
        // Do not restart a closed sheet's entire queue for every small update.
        if visible || loading || interrupted || (job != nil && item != nil) { load(replacing:item) }
    }

    func refreshFailed(_ path: String, message: String) {
        refreshInterrupted()
        if removedPath == path {
            removedPath = nil
            needsReload = true
            issue = "휴지통 이동 완료 · 색인 갱신 실패. " + message
        } else { issue = message }
    }
}
