import AppKit
import Combine
import CoreServices
import Darwin
import FSQScan

private final class ScanJob: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

@MainActor
final class Explorer: ObservableObject {
    @Published private(set) var snapshot: DiskSnapshot?
    @Published var selected: Int?
    @Published private(set) var scanning: URL?
    @Published private(set) var scanDetail: IndexProgress?
    @Published private(set) var openingIndex = false
    @Published private(set) var status = ""
    @Published var failure: String? { didSet { scheduleAutomaticRefresh() } }
    private(set) var index: DiskIndex?
    private var active: ScanJob?
    let directory: URL
    private let defaults: UserDefaults
    private let watchChanges: Bool
    private var reading: ScanJob?
    private var monitor: FolderMonitor?
    private var acknowledged: [String: UInt64] = [:]
    @Published private(set) var changes = FolderChanges()
    @Published private(set) var monitoring = false
    @Published var showingReadIssues = false { didSet { scheduleAutomaticRefresh() } }
    @Published var presentingTools = false { didSet { scheduleAutomaticRefresh() } }
    @Published var readAttempts = ReadAttempts()
    @Published var automaticRefreshEnabled: Bool {
        didSet {
            defaults.set(automaticRefreshEnabled, forKey: "automaticFolderRefreshEnabled")
            if automaticRefreshEnabled {
                enqueueAutomaticRefresh(Array(changes.pending.keys))
            }
            else {
                autoRefreshWork?.cancel(); autoRefreshWork = nil
                autoQueue = AutoRefreshQueue()
                if automaticJob != nil { cancel() }
                automaticRefreshStatus = nil
            }
        }
    }
    @Published private(set) var automaticRefreshStatus: String?
    private var autoQueue = AutoRefreshQueue()
    private var autoRefreshWork: DispatchWorkItem?
    private var automaticJob: ScanJob?
    @Published var rebuild: DiskIndex? { didSet { scheduleAutomaticRefresh() } }
    @Published var showingSearch = false { didSet { scheduleAutomaticRefresh() } }
    @Published var previewURL: URL? { didSet { scheduleAutomaticRefresh() } }
    @Published var trashRequest: TrashRequest? { didSet { scheduleAutomaticRefresh() } }
    @Published var movingToTrash = false { didSet { scheduleAutomaticRefresh() } }
    @Published var lastMove: SpaceReceipt?
    @Published var showingReceipt = false { didSet { scheduleAutomaticRefresh() } }
    let cleanup = CleanupModel()
    @Published var showingCleanup = false { didSet { scheduleAutomaticRefresh() } }

    private struct Visit {
        let path: String
        let selection: String?
    }
    private enum Direction { case back, forward, visit }
    @Published private var backStack: [Visit] = []
    @Published private var forwardStack: [Visit] = []
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var busy: Bool { scanning != nil || movingToTrash }
    var canPreview: Bool { !showingSearch && selectedEntry.map { $0.kind != kindLink } == true }
    var selectedEntry: MapEntry? {
        guard let snapshot, let selected, snapshot.entries.indices.contains(selected) else { return nil }
        return snapshot.entries[selected]
    }

    init(directory: URL = DiskIndex.cacheDirectory, defaults: UserDefaults = .standard, watchChanges: Bool = true) {
        self.directory = directory
        self.defaults = defaults
        self.watchChanges = watchChanges
        automaticRefreshEnabled = defaults.object(forKey: "automaticFolderRefreshEnabled") as? Bool ?? false
    }

    private var destination = ""
    private var opened = false
    private let worker = DispatchQueue(label: "com.ga-ut.fsq.diskmap.write", qos: .utility)
    private let reader = DispatchQueue(label: "com.ga-ut.fsq.diskmap.read", qos: .userInitiated)
    var canGoUp: Bool { snapshot != nil && snapshot?.path != index?.root }
    var selectedPath: String? {
        guard let snapshot else { return nil }
        if let selected, snapshot.entries.indices.contains(selected) { return snapshot.entries[selected].path }
        return snapshot.path
    }

    func launch() {
        guard !opened else { return }
        opened = true
        let args = CommandLine.arguments.dropFirst()
        if args.count == 1, let path = args.first, path.hasPrefix("/") {
            start(URL(fileURLWithPath: path))
        } else if let path = defaults.string(forKey: "lastIndexedRoot"),
                  let saved = try? DiskIndex(root: URL(fileURLWithPath: path), directory: directory) {
            guard (try? saved.hasMap()) == true else {
                if FileManager.default.fileExists(atPath: saved.url.path) { rebuild = saved }
                return
            }
            let lastPage = defaults.string(forKey: "lastIndexedPage") ?? saved.root
            run(saved, path: saved.root, opening: true, showPath: lastPage)
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.prompt = "열기"
        if panel.runModal() == .OK, let folder = panel.url { start(folder) }
    }

    func start(_ root: URL, independent: Bool = false) {
        guard !movingToTrash else { return }
        do {
            let requested = try DiskIndex(root: root, directory: directory)
            failure = nil; rebuild = nil
            if !independent, let index, DiskIndex.contained(requested.root, in: index.root),
               let live = try? DiskIndex(root: URL(fileURLWithPath: index.root), directory: directory),
               live.url == index.url {
                guard (try? index.hasMap()) == true else {
                    if requested.root == index.root { rebuild = requested; return }
                    run(requested, path: requested.root, opening: true)
                    return
                }
                if try index.hasDirectory(requested.root) {
                    cancel()
                    status = "저장한 색인"
                    show(requested.root)
                    return
                }
            }
            run(requested, path: requested.root, opening: true)
        } catch { failure = error.localizedDescription }
    }

    func rebuildIndex(_ store: DiskIndex) {
        rebuild = nil
        run(store, path: store.root, opening: true, force: true)
    }

    private func listen(_ store: DiskIndex, since: UInt64) {
        monitor = nil
        changes = FolderChanges()
        acknowledged = [:]
        autoQueue = AutoRefreshQueue()
        automaticRefreshStatus = nil
        guard watchChanges else { return }
        monitor = FolderMonitor(store, since: since) { [weak self] events, lost in
            self?.receiveChanges(events,lost:lost,for:store)
        }
        monitoring = monitor != nil
    }

    func receiveChanges(_ events: [(String,UInt64)], lost: UInt64?, for store: DiskIndex) {
        guard index?.url == store.url else { return }
        var next = changes
        var touched = [String]()
        if let lost { next.overflow(lost) }
        for (path, id) in events {
            if acknowledged.contains(where: { id <= $0.value && DiskIndex.contained(path, in: $0.key) }) { continue }
            next.add(path, id: id)
            touched.append(path)
            if automaticRefreshEnabled && !next.uncertain {
                autoQueue.add(path, root:store.root)
            }
        }
        // The map keeps just 2,048 paths for display. Cleanup receives the
        // entire batch, including paths that didn't fit into that list.
        cleanup.changed(touched,index:store,lost:lost != nil)
        changes = next
        if next.uncertain {
            automaticRefreshStatus = "변경 목록 불완전 · 수동 갱신 필요"
            autoQueue = AutoRefreshQueue()
        } else { scheduleAutomaticRefresh() }
    }

    func rescan() {
        guard let index, let selectedPath, !movingToTrash else { return }
        run(index, path: selectedPath, opening: false)
    }

    func refreshItem(_ path: String) {
        guard let index, scanning == nil, !movingToTrash else { return }
        run(index, path: path, opening: false)
    }

    private func run(_ store: DiskIndex, path: String, opening: Bool, showPath: String? = nil, force: Bool = false, automatic: Bool = false) {
        cancel()
        let job = ScanJob()
        let started = FSEventsGetCurrentEventId()
        active = job; scanning = URL(fileURLWithPath: path)
        if automatic { automaticJob = job }
        openingIndex = opening
        scanDetail = nil
        failure = nil
        worker.async {
            do {
                let reused = opening && !force ? try store.hasMap() : false
                if !reused {
                    try store.refresh(path, onlyIfMissing: opening && !force, automatic:automatic, scanProgress: { detail in
                        DispatchQueue.main.async { if self.active === job { self.scanDetail = detail } }
                    }, cancelled: { job.cancelled })
                }
                DispatchQueue.main.async {
                    guard self.active === job else { return }
                    self.active = nil; self.scanning = nil
                    if opening {
                        if self.index?.url != store.url {
                            self.cleanup.detach()
                            self.readAttempts = ReadAttempts()
                        }
                        self.backStack = []; self.forwardStack = []
                        self.previewURL = nil
                        self.index = store
                        self.snapshot = nil; self.selected = nil
                        self.defaults.set(store.root, forKey: "lastIndexedRoot")
                        self.listen(store, since: started)
                    } else {
                        let full = path == store.root
                        self.changes.acknowledge(path, through: started, full: full)
                        self.acknowledged = self.acknowledged.filter { !DiskIndex.contained($0.key, in: path) }
                        self.acknowledged[path] = started
                        self.autoQueue.acknowledge(path, pending:self.changes.pending, full:full)
                        if full { self.automaticRefreshStatus = nil }
                        if self.acknowledged.count > 512 {
                            self.acknowledged = self.acknowledged.filter { $0.value >= started }
                        }
                    }
                    if !reused {
                        self.readAttempts.clear(scope: path)
                        self.cleanup.indexChanged(path,index:store)
                    }
                    let kind = automatic ? "자동" : "부분"
                    self.status = reused ? "저장한 색인" : path == store.root ? "전체 색인 완료" : kind + " 갱신 완료 · " + baseName(path)
                    self.show(opening ? (showPath ?? store.root) : self.destination)
                    if automatic {
                        self.automaticJob = nil
                        self.automaticRefreshStatus = self.status
                    }
                    if !opening { self.scheduleAutomaticRefresh() }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.active === job else { return }
                    self.active = nil; self.scanning = nil
                    if !self.showingCleanup { self.cleanup.refreshInterrupted() }
                    if automatic && !self.automaticRefreshEnabled {
                        self.automaticJob = nil
                        return
                    }
                    if self.showingCleanup && !opening {
                        self.cleanup.refreshFailed(path,message:error.localizedDescription)
                        self.readAttempts.record(error,scope:path)
                    } else if error is IndexUnavailable && !force && !automatic { self.rebuild = store }
                    else {
                        if self.index?.url == store.url { self.readAttempts.record(error, scope: path) }
                        let restricted = (error as? ReadFailure).map {
                            !$0.issues.isEmpty && $0.issues.allSatisfy { ReadReason($0.code) == .permission }
                        } ?? false
                        if restricted && self.index?.url == store.url {
                            self.status = "접근 제한 · 이전 색인 유지"
                        } else if !automatic { self.failure = error.localizedDescription }
                    }
                    if automatic {
                        self.automaticJob = nil
                        self.automaticRefreshStatus = "일부 폴더 갱신 실패 · 수동 확인 필요"
                    }
                    if !opening { self.scheduleAutomaticRefresh() }
                }
            }
        }
    }

    private var canAutoRefresh: Bool {
        automaticRefreshEnabled && !changes.uncertain && !busy && !showingCleanup &&
        !showingSearch && !showingReceipt && !showingReadIssues && !presentingTools &&
        trashRequest == nil && previewURL == nil && failure == nil && rebuild == nil
    }

    private func scheduleAutomaticRefresh() {
        guard automaticRefreshEnabled, index != nil else { return }
        if autoQueue.overflowed {
            automaticRefreshStatus = "변경이 많아 직접 갱신이 필요합니다."
            return
        }
        guard canAutoRefresh, !autoQueue.paths.isEmpty, autoRefreshWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.autoRefreshWork = nil
            self?.runNextAutomaticRefresh()
        }
        autoRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline:.now() + 1.5, execute:work)
    }

    func enqueueAutomaticRefresh(_ paths: [String]) {
        guard automaticRefreshEnabled, let root = index?.root else { return }
        for path in paths { autoQueue.add(path,root:root) }
        scheduleAutomaticRefresh()
    }

    private func runNextAutomaticRefresh() {
        guard canAutoRefresh, automaticJob == nil, let index, let changed = autoQueue.takeNext() else { return }
        let check = ScanJob()
        automaticJob = check
        automaticRefreshStatus = "변경된 항목 확인 중"
        worker.async {
            let target = try? AutoRefreshQueue.target(changed,in:index)
            DispatchQueue.main.async {
                guard self.automaticJob === check else { return }
                self.automaticJob = nil
                guard self.automaticRefreshEnabled, self.index?.url == index.url,
                      !self.changes.uncertain, !self.autoQueue.overflowed else { return }
                guard self.canAutoRefresh else {
                    self.autoQueue.add(changed,root:index.root)
                    return
                }
                guard let target else {
                    self.automaticRefreshStatus = "자동 갱신 범위 밖 · 직접 갱신 필요"
                    self.scheduleAutomaticRefresh()
                    return
                }
                self.automaticRefreshStatus = "변경된 항목 갱신 중 · " + baseName(target)
                self.run(index, path:target, opening:false, automatic:true)
            }
        }
    }

    func back() {
        if let target = backStack.last { navigate(target, direction: .back) }
    }
    func forward() {
        if let target = forwardStack.last { navigate(target, direction: .forward) }
    }
    func show(_ path: String) {
        navigate(Visit(path: path, selection: nil), direction: .visit)
    }
    func locate(_ file: String) {
        guard let index, file != index.root, DiskIndex.contained(file, in: index.root) else { return }
        navigate(Visit(path: parentDir(file), selection: file), direction: .visit)
    }
    private func navigate(_ target: Visit, direction: Direction) {
        guard let index else { return }
        let path = target.path
        reading?.cancel()
        let job = ScanJob()
        reading = job
        destination = path
        reader.async {
            guard !job.cancelled else { return }
            do {
                let page = try index.page(path, cancelled: { job.cancelled })
                DispatchQueue.main.async {
                    guard self.reading === job, self.index?.url == index.url else { return }
                    self.reading = nil
                    let current = self.snapshot.map { Visit(path: $0.path, selection: self.selectedEntry?.path) }
                    if direction == .back { _ = self.backStack.popLast() }
                    if direction == .forward { _ = self.forwardStack.popLast() }
                    if let current, current.path != page.path {
                        if direction == .back {
                            self.forwardStack.append(current)
                        } else if !DiskIndex.contained(current.path, in: page.path) || path == page.path {
                            self.backStack.append(current)
                            if self.backStack.count > 100 { self.backStack.removeFirst() }
                            if direction == .visit { self.forwardStack.removeAll() }
                        }
                    }
                    let selection = target.selection ?? current?.selection
                    self.previewURL = nil
                    self.selected = nil
                    self.snapshot = page; self.destination = page.path
                    self.defaults.set(page.path, forKey: "lastIndexedPage")
                    if let selection, selection != page.path, path == page.path {
                        self.selected = page.entries.firstIndex { $0.path == selection }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.reading === job, self.index?.url == index.url else { return }
                    self.reading = nil
                    if error is IndexUnavailable || !FileManager.default.fileExists(atPath: index.url.path) {
                        self.rebuild = index
                    } else { self.failure = error.localizedDescription }
                }
            }
        }
    }

    func cancel() {
        if active != nil { cleanup.refreshInterrupted() }
        active?.cancel(); active = nil; scanning = nil
        automaticJob = nil
    }
    func up() { if canGoUp, let path = snapshot?.path { show(parentDir(path)) } }
    func enter(_ id: Int) {
        guard let snapshot, snapshot.entries.indices.contains(id) else { return }
        let entry = snapshot.entries[id]
        if entry.kind == kindDir { show(entry.path) } else { selected = id; reveal() }
    }
    func reveal() {
        if let selectedPath { reveal(selectedPath) }
    }
    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
