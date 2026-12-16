import Foundation
import FSQScan

struct CleanupProposal: Identifiable {
    let id = UUID()
    let plan: CleanupPlan
    let scope: String
    let filtered: Bool
}

enum CleanupDestination: String, CaseIterable {
    case trash = "휴지통으로 이동"
    case erase = "바로 영구 삭제"

    func execute(_ url: URL) throws {
        switch self {
        case .trash: try FileManager.default.trashItem(at:url,resultingItemURL:nil)
        case .erase:
            do { try FileManager.default.removeItem(at:url) }
            catch {
                throw IndexError("일부만 삭제됐을 수 있습니다. 상위 폴더를 갱신하세요. " + error.localizedDescription)
            }
        }
    }
}

struct CleanupOutcome {
    let destination: CleanupDestination
    let requested: Int
    let completed: [CleanupItem]
    let skipped: [(path:String,reason:String)]
    let receipt: SpaceReceipt
    let indexWarning: String?
    var stopped: Int { requested - completed.count - skipped.count }
}

@MainActor
final class CleanupBatch: ObservableObject {
    @Published private(set) var prepared: [CleanupPermit]?
    @Published private(set) var processed = 0
    @Published private(set) var stopping = false
    @Published private(set) var indexing = false
    @Published private(set) var running = false
    @Published private(set) var outcome: CleanupOutcome?
    @Published private(set) var issue: String?
    @Published private(set) var estimating = false
    private var inventory: ReclaimInventory?
    private var proposalID: UUID?

    func estimate(for paths: Set<String>) -> ReclaimEstimate? {
        inventory?.estimate(for:paths)
    }

    func prepare(_ proposal: CleanupProposal, store: DiskIndex,
                 onPrepared: (([CleanupPermit]) -> Void)? = nil) async {
        guard prepared == nil else { return }
        let work = Task.detached(priority:.userInitiated) {
            proposal.plan.permits.filter { permit in
                let item = permit.item
                return !Task.isCancelled && DiskIndex.contained(item.id,in:proposal.scope) &&
                    (try? TrashRequest.validate(item.entry,store:store)) != nil && BatchEvidence.verifies(item)
            }
        }
        let results = await withTaskCancellationHandler(operation:{ await work.value },onCancel:{ work.cancel() })
        guard !Task.isCancelled else { return }
        prepared = results
        proposalID = proposal.id
        guard !results.isEmpty else { return }
        estimating = true
        onPrepared?(results)
        inventory = await ReclaimInventory.preview(results.map(\.item.id))
        estimating = false
    }

    func stop() { if running { stopping = true } }

    // The selection can shrink on a failed recheck but can never grow after
    // confirmation. A new candidate or a changed filter cannot authorize a move.
    func run(_ proposal: CleanupProposal, selected: Set<String>, destination: CleanupDestination,
             explorer: Explorer, store: DiskIndex,
             perform: (@Sendable (URL) throws -> Void)? = nil) async {
        guard !running, !estimating, outcome == nil, let prepared, proposalID == proposal.id, !selected.isEmpty else { return }
        let approved = prepared.filter { selected.contains($0.item.id) }
        guard approved.count == selected.count, !explorer.busy, explorer.showingCleanup,
              explorer.index?.url == store.url, explorer.snapshot?.path == proposal.scope else {
            issue = "검사 범위가 바뀌었습니다. 창을 닫고 다시 확인하세요."
            return
        }
        let model = explorer.cleanup
        running = true
        explorer.movingToTrash = true
        defer { explorer.movingToTrash = false; running = false }
        // Measure on the target volume, even when the map began at /.
        let meter = approved.first.map { parentDir($0.item.id) } ?? proposal.scope
        let oneVolume = Set(approved.map(\.item.entry.device)).count == 1
        let before = oneVolume ? DiskSpace.sample(meter) : nil
        var moved = [CleanupItem](), skipped = [(path:String,reason:String)]()
        var bytes: Int64 = 0
        for permit in approved {
            guard !stopping, !Task.isCancelled, explorer.showingCleanup,
                  explorer.index?.url == store.url, explorer.snapshot?.path == proposal.scope else { break }
            let item = permit.item
            defer { processed += 1 }
            guard model.stillApproved(permit,in:store) else {
                skipped.append((item.id,"검사 이후 변경되었거나 확인 시간이 지났습니다."))
                continue
            }
            do {
                try await Task.detached(priority:.utility) {
                    let request = try TrashRequest(store:store,entry:item.entry,permit:permit)
                    try request.perform(batch:true) { url in
                        if let perform { try perform(url) }
                        else { try destination.execute(url) }
                    }
                }.value
                moved.append(item)
                bytes += item.bytes
            } catch {
                skipped.append((item.id,error.localizedDescription))
            }
        }

        // A stop only cancels remaining moves. Always account for earlier
        // successes and release the writer before reloading the current page.
        // Sample before our own SQLite updates can consume space. Give APFS
        // a short window to account for deferred frees on permanent deletion.
        let after: DiskSpace?
        if moved.isEmpty || before == nil { after = nil }
        else if destination == .erase { after = await DiskSpace.settled(meter) }
        else { after = DiskSpace.sample(meter) }
        var warning: String?
        if !moved.isEmpty {
            indexing = true
            do {
                try await Task.detached(priority:.utility) { [moved] in
                    try store.applyCleanupMoves(moved)
                }.value
            } catch {
                warning = "정리는 완료했지만 색인에 반영하지 못했습니다. 해당 상위 폴더를 갱신하세요."
            }
        }
        let receipt = SpaceReceipt(folder:meter,bytes:bytes,before:before,after:after,
                                   permanent:destination == .erase,estimate:estimate(for:Set(moved.map(\.id))))
        model.finishBatch(moved,skipped:skipped.map(\.path),index:store,indexFailed:warning != nil)
        if !moved.isEmpty {
            explorer.lastMove = receipt
            if warning == nil, explorer.index?.url == store.url { explorer.show(proposal.scope) }
        }
        outcome = CleanupOutcome(destination:destination,requested:approved.count,completed:moved,
                                 skipped:skipped,receipt:receipt,indexWarning:warning)
        indexing = false
    }
}
