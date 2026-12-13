import Foundation
import XCTest
import FSQScan
@testable import DiskMap

final class CleanupHistoryTests: XCTestCase {
    private var base: URL!
    private var index: DiskIndex!
    private var items: [CleanupItem]!
    private var checkpoint: UInt64!
    private var sidecar: URL { URL(fileURLWithPath:index.url.path + CleanupHistory.suffix) }

    override func setUpWithError() throws {
        let fm = FileManager.default
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let root = base.appendingPathComponent("root")
        for project in ["a","b"] {
            let folder = root.appendingPathComponent(project)
            try fm.createDirectory(at:folder.appendingPathComponent(".git"), withIntermediateDirectories:true)
            try fm.createDirectory(at:folder.appendingPathComponent(".build"), withIntermediateDirectories:true)
            try Data([1]).write(to:folder.appendingPathComponent("Package.swift"))
            try Data(repeating:1,count:4096).write(to:folder.appendingPathComponent(".build/a.o"))
        }
        index = try DiskIndex(root:root,directory:base.appendingPathComponent("cache"))
        try index.refresh(index.root)
        items = try CleanupCatalog.load(index,scope:index.root).items.sorted { $0.id < $1.id }
        XCTAssertEqual(items.count,2)
        checkpoint = CleanupHistory.checkpoint()
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }

    private func probe(_ path: String = "/unrelated") throws -> CleanupProbe {
        try CleanupProbe(lsofOutput:Data("p1\0\nf0\0tDIR\0n\(path)\0\n".utf8))
    }

    // A synthetic review never invokes live lsof, Git or a filesystem move.
    private func review(_ item: CleanupItem, _ risk: CleanupRisk = .candidate) -> CleanupReview {
        let permit = risk == .candidate ? CleanupPermit(item:item,signature:Data(repeating:17,count:32)) : nil
        return CleanupReview(assessment:.init(risk:risk,reason:"fixture"),permit:permit,
                             modified:Date(timeIntervalSinceNow:-172_800))
    }

    private func saved(_ overrides: [String:CleanupReview] = [:]) {
        let reviews = Dictionary(uniqueKeysWithValues:items.map { ($0.id,overrides[$0.id] ?? review($0)) })
        CleanupHistory(index:index).save(items:items,reviews:reviews,since:checkpoint)
    }

    private func restored(_ paths: Set<String>? = []) async throws -> [String:CleanupReview] {
        let history = CleanupHistory(index:index) { _,since in
            XCTAssertEqual(since,self.checkpoint)
            return paths
        }
        return await history.restore(items:items,probe:try probe())
    }

    func testRestartKeepsOnlyStableMatchingReviewsAndPreservesInspectionDate() async throws {
        let first = items[0], second = items[1]
        let original = review(first)
        saved([first.id:original,second.id:review(second,.protected)])
        let values = try await restored()
        XCTAssertEqual(values.count,2)
        XCTAssertEqual(values[first.id]?.permit?.signature,original.permit?.signature)
        XCTAssertEqual(values[first.id]?.inspectedAt,original.inspectedAt)
        XCTAssertNil(values[second.id]?.permit)
        XCTAssertEqual(values[second.id]?.assessment.risk,.protected)
        let bytes = try Data(contentsOf:sidecar)
        XCTAssertNil(bytes.range(of:Data(index.root.utf8)))
        let attributes = try FileManager.default.attributesOfItem(atPath:sidecar.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int,0o600)
        let history = CleanupHistory(index:index) { _,_ in [] }
        let opened = try probe(try XCTUnwrap(first.project) + "/Sources/file")
        let busy = await history.restore(items:items,probe:opened)
        XCTAssertEqual(Set(busy.keys),[second.id])
        let replaced = CleanupItem(entry:second.entry,category:second.category,project:second.project,files:second.files + 1)
        let mismatch = await history.restore(items:[replaced],probe:try probe())
        XCTAssertTrue(mismatch.isEmpty)
    }

    func testChangeWhileClosedInvalidatesOnlyAffectedItemsAndLossRejectsEverything() async throws {
        saved()
        let first = items[0], second = items[1]
        for event in [first.id + "/output", try XCTUnwrap(first.project) + "/.git/index", first.id] {
            let result = try await restored([event])
            XCTAssertEqual(Set(result.keys),[second.id])
        }
        let lost = try await restored(nil)
        XCTAssertTrue(lost.isEmpty)
        let cancelling = CleanupHistory(index:index) { _,_ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }
        let cancelled = try await Task { await cancelling.restore(items:items,probe:try probe()) }.value
        XCTAssertTrue(cancelled.isEmpty)
    }

    func testSavingOneProjectPreservesOthersWithoutRenewingTheirCheckpoint() async throws {
        let first = items[0], second = items[1]
        saved()
        let history = CleanupHistory(index:index)
        history.save(items:[first],reviews:[first.id:review(first,.busy)],
                     since:CleanupHistory.checkpoint(),scope:try XCTUnwrap(first.project))
        let remaining = try await restored()
        XCTAssertEqual(Set(remaining.keys),[second.id])
        let changedWhileAway = try await restored([second.id + "/file"])
        XCTAssertTrue(changedWhileAway.isEmpty)
        history.save(items:[first],reviews:[first.id:review(first,.protected)],
                     since:CleanupHistory.checkpoint(),scope:try XCTUnwrap(first.project))
        let combined = try await restored()
        XCTAssertEqual(combined[first.id]?.assessment.risk,.protected)
        XCTAssertEqual(combined[second.id]?.assessment.risk,.candidate)
    }

    func testLocalReplayOfAChildWriteWhileClosed() async throws {
        // FSEvents journal availability is host-dependent. This opt-in test
        // uses only the synthetic tree, with no UI, Git or actual lsof calls.
        guard ProcessInfo.processInfo.environment["FSQ_CLEANUP_EVENTS_TEST"] == "1" else {
            throw XCTSkip("Set FSQ_CLEANUP_EVENTS_TEST=1 on a Mac with an FSEvents journal")
        }
        let first = items[0], second = items[1]
        let marker = index.root + "/ready"
        let child = first.id + "/a.o"
        let ready = expectation(description:"FSEvents sees fixture root")
        let changed = expectation(description:"FSEvents sees write after checkpoint")
        ready.assertForOverFulfill = false
        changed.assertForOverFulfill = false
        let setupMonitor = try XCTUnwrap(FolderMonitor(index,since:checkpoint,historyDone:{}) { events, _ in
            if events.contains(where:{ $0.0 == marker }) { ready.fulfill() }
        })
        defer { withExtendedLifetime(setupMonitor) {} }
        try Data([42]).write(to:URL(fileURLWithPath:marker))
        await fulfillment(of:[ready],timeout:8)
        checkpoint = CleanupHistory.checkpoint()
        saved()
        let unchanged = await CleanupHistory(index:index).restore(items:items,probe:try probe())
        XCTAssertEqual(Set(unchanged.keys),[first.id,second.id])
        let monitor = try XCTUnwrap(FolderMonitor(index,since:checkpoint,historyDone:{}) { events, _ in
            if events.contains(where:{ $0.0 == child }) { changed.fulfill() }
        })
        defer { withExtendedLifetime(monitor) {} }
        try Data(repeating:2,count:4096).write(to:URL(fileURLWithPath:child))
        await fulfillment(of:[changed],timeout:8)
        let recovered = await CleanupHistory(index:index).restore(items:items,probe:try probe())
        XCTAssertEqual(Set(recovered.keys),[second.id])
    }

    func testFreshLivenessRequiredForVolatileExpiredAndMismatchedDecisions() async throws {
        let first = items[0], second = items[1]
        saved([first.id:review(first,.busy),second.id:review(second,.unknown)])
        let volatile = try await restored()
        XCTAssertTrue(volatile.isEmpty)
        var stale = review(first)
        stale.inspectedAt = Date(timeIntervalSinceNow:-86_401)
        saved([first.id:stale,second.id:review(first)])
        let expired = try await restored()
        XCTAssertTrue(expired.isEmpty)
        var aging = review(first,.review)
        aging.inspectedAt = Date(timeIntervalSinceNow:-100)
        aging.modified = Date(timeIntervalSinceNow:-86_450)
        saved([first.id:aging])
        let recheck = try await restored()
        XCTAssertEqual(Set(recheck.keys),[second.id])
    }

    func testCorruptOrSymlinkHistoryCannotSupplyResultsAndRemovalFollowsIndex() async throws {
        let fm = FileManager.default
        saved()
        try Data([1,2,3]).write(to:sidecar)
        let corrupt = try await restored()
        XCTAssertTrue(corrupt.isEmpty)
        try fm.removeItem(at:sidecar)
        let outside = base.appendingPathComponent("untouched")
        try Data([44]).write(to:outside)
        try fm.createSymbolicLink(at:sidecar,withDestinationURL:outside)
        saved()
        let linked = try await restored()
        XCTAssertTrue(linked.isEmpty)
        XCTAssertEqual(try Data(contentsOf:outside),Data([44]))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath:sidecar.path),outside.path)
        try fm.removeItem(at:sidecar)
        saved()
        let indexItem = try XCTUnwrap(IndexLibrary.load(directory:index.directory,active:nil).first)
        try IndexLibrary.remove(indexItem,directory:index.directory,active:nil,busy:false)
        XCTAssertFalse(fm.fileExists(atPath:sidecar.path))
        saved()
        XCTAssertFalse(fm.fileExists(atPath:sidecar.path))
    }
}
