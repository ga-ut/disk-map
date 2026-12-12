import AppKit
import Combine
import CoreServices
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
    @Published var failure: String?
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
    @Published var rebuild: DiskIndex?

    init(directory: URL = DiskIndex.cacheDirectory, defaults: UserDefaults = .standard, watchChanges: Bool = true) {
        self.directory = directory
        self.defaults = defaults
        self.watchChanges = watchChanges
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
        guard watchChanges else { return }
        monitor = FolderMonitor(store, since: since) { [weak self] events, lost in
            guard let self, self.index?.url == store.url else { return }
            var next = self.changes
            if let lost { next.overflow(lost) }
            for (path, id) in events {
                if self.acknowledged.contains(where: { id <= $0.value && DiskIndex.contained(path, in: $0.key) }) { continue }
                next.add(path, id: id)
            }
            self.changes = next
        }
        monitoring = monitor != nil
    }

    func rescan() {
        guard let index, let selectedPath else { return }
        run(index, path: selectedPath, opening: false)
    }

    func refreshItem(_ path: String) {
        guard let index, scanning == nil else { return }
        run(index, path: path, opening: false)
    }

    private func run(_ store: DiskIndex, path: String, opening: Bool, showPath: String? = nil, force: Bool = false) {
        cancel()
        let job = ScanJob()
        let started = FSEventsGetCurrentEventId()
        active = job; scanning = URL(fileURLWithPath: path)
        openingIndex = opening
        scanDetail = nil
        failure = nil
        worker.async {
            do {
                let reused = opening && !force ? try store.hasMap() : false
                if !reused {
                    try store.refresh(path, onlyIfMissing: opening && !force, scanProgress: { detail in
                        DispatchQueue.main.async { if self.active === job { self.scanDetail = detail } }
                    }, cancelled: { job.cancelled })
                }
                DispatchQueue.main.async {
                    guard self.active === job else { return }
                    self.active = nil; self.scanning = nil
                    if opening {
                        self.index = store
                        self.snapshot = nil; self.selected = nil
                        self.defaults.set(store.root, forKey: "lastIndexedRoot")
                        self.listen(store, since: started)
                    } else {
                        let full = path == store.root
                        self.changes.acknowledge(path, through: started, full: full)
                        self.acknowledged = self.acknowledged.filter { !DiskIndex.contained($0.key, in: path) }
                        self.acknowledged[path] = started
                    }
                    self.status = reused ? "저장한 색인" : path == store.root ? "전체 색인 완료" : "부분 갱신 완료 · " + baseName(path)
                    self.show(opening ? (showPath ?? store.root) : self.destination)
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.active === job else { return }
                    self.active = nil; self.scanning = nil
                    if error is IndexUnavailable && !force { self.rebuild = store }
                    else { self.failure = error.localizedDescription }
                }
            }
        }
    }

    func show(_ path: String) {
        guard let index else { return }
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
                    let selection = self.selected == nil ? nil : self.selectedPath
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

    func cancel() { active?.cancel(); active = nil; scanning = nil }
    func up() { if canGoUp, let path = snapshot?.path { show(parentDir(path)) } }
    func enter(_ id: Int) {
        guard let snapshot, snapshot.entries.indices.contains(id) else { return }
        let entry = snapshot.entries[id]
        if entry.kind == kindDir { show(entry.path) } else { selected = id; reveal() }
    }
    func reveal() {
        if let selectedPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: selectedPath)]) }
    }
}
