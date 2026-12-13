import Foundation
import FSQScan

/// One session per explorer. The catalog and completed reviews outlive a sheet.
/// A review speeds up presentation only. Moving always runs CleanupPermit.validate.
@MainActor
final class CleanupModel: ObservableObject {
    @Published private(set) var catalog: CleanupCatalog?
    @Published private(set) var reviews = [String:CleanupReview]()
    @Published var issue: String?
    @Published private(set) var progress: String?
    @Published private(set) var restored = Set<String>()
    @Published private(set) var movedCount = 0
    @Published private(set) var movedBytes: Int64 = 0
    @Published private(set) var loading = false
    private(set) var catalogReads = 0
    private var cache = CleanupReviewCache()
    private var read: Task<Void,Never>?
    private var job: Task<Void,Never>?
    private var scheduled: Task<Void,Never>?
    private var active = [CleanupItem]()
    private var invalid = Set<String>()
    private var readID = UUID()
    private var passID = UUID()
    private var loadedAt = Date.distantPast
    private var scope = ""
    private var store: DiskIndex?
    private var visible = false
    private var needsReload = false
    private var removedPath: String?
    private let capture: () throws -> CleanupProbe
    typealias Inspector = (CleanupItem, DiskIndex, CleanupProbe, [String:SimulatorState]) throws -> CleanupReview
    private let inspect: Inspector

    init(capture: @escaping () throws -> CleanupProbe = CleanupProbe.capture,
         inspect: @escaping Inspector = CleanupReview.inspect) {
        self.capture = capture
        self.inspect = inspect
    }

    func open(_ index: DiskIndex, scope: String) {
        visible = true
        if store?.url != index.url || self.scope != scope {
            if store?.url != index.url { cache.clear() }
            closeJobs()
            catalog = nil
            reviews = [:]; restored = []
            movedCount = 0; movedBytes = 0
            self.scope = scope
            store = index
        }
        let age = Date().timeIntervalSince(loadedAt)
        if let catalog, !needsReload, (0..<600).contains(age) {
            restore(catalog, index:index)
            startLargest(catalog.items)
        } else { load() }
    }

    func close() {
        visible = false
        closeJobs()
    }

    private func closeJobs() {
        cancel()
        readID = UUID()
        read?.cancel(); read = nil
        loading = false
    }

    private func restore(_ catalog: CleanupCatalog, index: DiskIndex) {
        var saved = [String:CleanupReview]()
        let now = Date()
        for item in catalog.items {
            if let review = cache.lookup(item,index:index,now:now) { saved[item.id] = review }
        }
        reviews = saved
        restored = Set(saved.keys)
    }

    // A bounded in-memory pass. No file or Git queries on a timer.
    func expire() {
        guard visible, let store, let catalog, !reviews.isEmpty else { return }
        let now = Date()
        // Keep non-actionable explanations visible during this visit. On
        // reopening the sheet they must still pass the cache freshness check.
        for item in catalog.items where reviews[item.id]?.permit != nil {
            if cache.lookup(item,index:store,now:now) == nil {
                restored.remove(item.id)
                reviews[item.id] = CleanupReview(assessment:.init(risk:.review,
                    reason:"검사한 지 10분이 지났습니다. 다시 검사하면 최신 상태를 확인할 수 있습니다."))
            }
        }
    }

    private func load(replacing item: CleanupItem? = nil) {
        guard let store, visible else { return }
        closeJobs()
        let token = readID, scope = self.scope, old = catalog
        issue = nil; loading = true; needsReload = true
        if item == nil { catalog = nil; catalogReads += 1 }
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
                self.loadedAt = Date()
                self.restore(catalog,index:store)
                if let item, let refreshed = catalog.items.first(where:{ $0.id == item.id }) {
                    self.check([refreshed])
                } else { self.startLargest(catalog.items) }
            } catch {
                guard let self, token == self.readID, !Task.isCancelled else { return }
                self.catalog = nil; self.loading = false
                self.issue = error.localizedDescription
            }
        }
    }

    func cancel() {
        scheduled?.cancel(); scheduled = nil
        passID = UUID()
        job?.cancel(); job = nil; progress = nil
        active = []; invalid = []
    }

    // Opening a sheet repeatedly should not enqueue the next ten each time.
    private func startLargest(_ items: [CleanupItem]) {
        let missing = items.prefix(10).filter { reviews[$0.id] == nil }
        if !missing.isEmpty && !missing.allSatisfy({ target in active.contains { $0.id == target.id } }) { check(missing) }
    }

    func focus(_ items: [CleanupItem]) {
        guard visible, !loading else { return }
        scheduled?.cancel()
        let first = Array(items.prefix(10))
        if first.count == 1 && active.contains(where:{ $0.id == first.first?.id }) { return }
        scheduled = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:250_000_000) } catch { return }
            guard let self, self.visible, !Task.isCancelled else { return }
            self.startLargest(first)
        }
    }

    func check(_ items: [CleanupItem]) {
        guard let store, visible, !loading, !items.isEmpty else { return }
        cancel()
        let batch = Array(items.prefix(10))
        let token = passID, capture = self.capture, inspect = self.inspect
        active = batch
        issue = nil; progress = "열린 파일 확인 중…"
        for item in batch {
            cache.invalidate(item.id,index:store)
            reviews.removeValue(forKey:item.id)
            restored.remove(item.id)
        }
        job = Task.detached(priority:.utility) { [weak self] in
            do {
                let probe = try capture()
                try Task.checkCancellation()
                let sims = batch.contains { $0.category == .simulator } ? (try? SimulatorState.devices()) ?? [:] : [:]
                try Task.checkCancellation()
                // Limit concurrent subprocesses and share one open-file snapshot per pass.
                try await withThrowingTaskGroup(of:(CleanupItem,CleanupReview).self) { group in
                    var pending = batch.makeIterator()
                    func submit(_ item: CleanupItem) {
                        group.addTask {
                            try Task.checkCancellation()
                            do { return (item,try inspect(item,store,probe,sims)) }
                            catch is CancellationError { throw CancellationError() }
                            catch { return (item,CleanupReview(assessment:.init(risk:.unknown,reason:error.localizedDescription))) }
                        }
                    }
                    for _ in 0..<2 { if let item = pending.next() { submit(item) } }
                    var done = 0
                    while let (item,result) = try await group.next() {
                        try Task.checkCancellation()
                        done += 1
                        await self?.record(result, item:item, completed:done, token:token)
                        if let item = pending.next() { submit(item) }
                    }
                }
                await self?.finish(token,failed:false)
            } catch {
                if !Task.isCancelled { await self?.finish(token,failed:true) }
            }
        }
    }

    private func record(_ result: CleanupReview, item: CleanupItem, completed: Int, token: UUID) {
        guard token == passID, let store else { return }
        progress = "검사 중  \(completed) / \(active.count)"
        guard !invalid.contains(item.id) else { return }
        cache.store(result,for:item,index:store)
        reviews[item.id] = result
    }

    private func finish(_ token: UUID, failed: Bool) {
        guard token == passID else { return }
        if failed { issue = "열린 파일을 확인할 수 없습니다. 잠시 후 다시 검사하세요." }
        active = []; invalid = []; job = nil; progress = nil
    }

    private func discard(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        reviews = reviews.filter { !paths.contains($0.key) }
        restored.subtract(paths)
    }

    func changed(_ paths: [String], index: DiskIndex, lost: Bool = false) {
        guard store?.url == index.url else { return }
        if lost {
            cache.clear(); reviews = [:]; restored = []
            invalid.formUnion(active.map(\.id))
            return
        }
        guard !paths.isEmpty, cache.count > 0 || !active.isEmpty else { return }
        discard(cache.invalidate(paths:paths,index:index))
        for item in active where paths.contains(where:{ CleanupReviewCache.affected(item,by:$0) }) {
            invalid.insert(item.id)
        }
    }

    func moved(_ item: CleanupItem, index: DiskIndex) {
        guard store?.url == index.url else { return }
        changed([item.id],index:index)
        if let catalog, catalog.items.contains(where:{ $0.id == item.id }) {
            self.catalog = catalog.removing(item)
            removedPath = item.id
            movedCount += 1
            movedBytes += item.bytes
        }
        issue = nil
    }

    func indexChanged(_ path: String, index: DiskIndex) {
        guard store?.url == index.url else { return }
        changed([path],index:index)
        if removedPath == path { removedPath = nil; return }
        guard DiskIndex.contained(path,in:scope) || DiskIndex.contained(scope,in:path) else { return }
        needsReload = true
        if visible { load(replacing:catalog?.items.first(where:{ $0.id == path })) }
    }

    func refreshFailed(_ path: String, message: String) {
        if removedPath == path {
            removedPath = nil
            needsReload = true
            issue = "휴지통 이동 완료 · 색인 갱신 실패. " + message
        } else { issue = message }
    }
}
