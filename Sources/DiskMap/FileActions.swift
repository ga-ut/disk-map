import AppKit
import Darwin
import FSQScan

/// A confirmation only applies to the live object that the user inspected.
struct TrashRequest: Identifiable {
    let id = UUID()
    let store: DiskIndex
    let entry: MapEntry
    private let changed: timespec
    private let permit: CleanupPermit?
    var reviewedItem: CleanupItem? { permit?.item }

    init(store: DiskIndex, entry: MapEntry, permit: CleanupPermit? = nil) throws {
        self.store = store
        self.entry = entry
        self.permit = permit
        if let permit, permit.item.id != entry.path { throw IndexError("검토 대상이 변경되었습니다.") }
        guard entry.inode != 0 else {
            throw IndexError("이전 색인에는 식별 정보가 없습니다. 선택한 항목을 갱신한 뒤 다시 시도하세요.")
        }
        changed = try Self.validate(entry, store: store).st_ctimespec
    }

    static func validate(_ entry: MapEntry, store: DiskIndex) throws -> stat {
        let path = entry.path
        let target = URL(fileURLWithPath: path)
        let stale = IndexError("항목이 바뀌었거나 이동되었습니다. 상위 폴더를 갱신해 주세요.")
        guard path != store.root, DiskIndex.contained(path, in: store.root),
              target.standardizedFileURL.path == path, entry.kind != kindLink,
              try DiskIndex(root: URL(fileURLWithPath: store.root), directory: store.directory).url == store.url
        else { throw stale }
        var parent = parentDir(path)
        while DiskIndex.contained(parent, in: store.root) {
            var info = stat()
            guard lstat(parent, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw stale }
            if parent == store.root { break }
            parent = parentDir(parent)
        }
        var live = stat()
        guard lstat(path, &live) == 0,
              live.st_mode & S_IFMT == (entry.kind == kindDir ? S_IFDIR : S_IFREG),
              entry.inode == 0 || (Int64(live.st_dev) == entry.device && Int64(bitPattern: live.st_ino) == entry.inode)
        else { throw stale }
        return live
    }

    func perform(batch: Bool = false, move: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }) throws {
        if batch && permit == nil { throw IndexError("일괄 정리에는 현재 검사 결과가 필요합니다.") }
        try permit?.validate(store,batch:batch)
        let current = try Self.validate(entry, store: store).st_ctimespec
        guard current.tv_sec == changed.tv_sec, current.tv_nsec == changed.tv_nsec else {
            throw IndexError("확인하는 동안 항목이 바뀌었습니다. 갱신 후 다시 확인하세요.")
        }
        try Task.checkCancellation()
        try move(URL(fileURLWithPath: entry.path))
    }
}

extension Explorer {
    func preview(_ entry: MapEntry) {
        guard let index else { return }
        if previewURL?.path == entry.path { previewURL = nil; return }
        do {
            _ = try TrashRequest.validate(entry, store: index)
            previewURL = URL(fileURLWithPath: entry.path)
        } catch { failure = error.localizedDescription }
    }

    func requestTrash(_ entry: MapEntry, permit: CleanupPermit? = nil) {
        guard let index, !movingToTrash, scanning == nil else { return }
        do {
            previewURL = nil
            trashRequest = try TrashRequest(store: index, entry: entry, permit: permit)
        } catch { failure = error.localizedDescription }
    }

    func confirmTrash(_ request: TrashRequest, estimate: ReclaimEstimate? = nil, move: (@Sendable (URL) throws -> Void)? = nil) {
        guard index?.url == request.store.url, scanning == nil, !movingToTrash else { return }
        movingToTrash = true
        Task {
            do {
                let receipt = try await Task.detached(priority: .userInitiated) {
                    let folder = parentDir(request.entry.path)
                    let before = DiskSpace.sample(folder)
                    if let move { try request.perform(move:move) }
                    else { try request.perform() }
                    return SpaceReceipt(folder:folder, bytes:request.entry.bytes, before:before, after:DiskSpace.sample(folder), estimate:estimate)
                }.value
                lastMove = receipt
                if let item = request.reviewedItem {
                    cleanup.moved(item,index:request.store)
                } else {
                    showingReceipt = true
                }
                movingToTrash = false
                if selectedPath == request.entry.path { selected = nil }
                if index?.url == request.store.url { refreshItem(request.entry.path) }
            } catch {
                movingToTrash = false
                let message = "휴지통으로 이동하지 못했습니다. " + error.localizedDescription
                if let item = request.reviewedItem, showingCleanup {
                    cleanup.changed([item.id], index:request.store)
                    cleanup.issue = message
                } else { failure = message }
            }
        }
    }
}
