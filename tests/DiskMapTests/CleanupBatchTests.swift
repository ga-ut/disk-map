import Combine
import Foundation
import XCTest
@testable import DiskMap

// Exercise the real Git check, live probe, approval and index update. The last
// move is always injected and confined to two siblings in a temporary folder.
@MainActor
final class CleanupBatchTests: XCTestCase {
    private struct Fixture {
        let explorer: Explorer
        let store: DiskIndex
        let batch: CleanupBatch
        let proposal: CleanupProposal
        let items: [CleanupItem]
        let destinations: [String:URL]

        @MainActor func close() {
            explorer.cleanup.close()
            explorer.cleanup.flushForExit()
            explorer.cleanup.detach()
        }
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw IndexError("Batch test timed out") }
            try await Task.sleep(nanoseconds:10_000_000)
        }
    }

    private func fixture() async throws -> Fixture {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("repo")
        let suite = "CleanupBatch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock {
            UserDefaults(suiteName:suite)?.removePersistentDomain(forName:suite)
            try FileManager.default.removeItem(at:base)
        }
        let git = try CleanupCommand.run("/usr/bin/git",["-C",root.path,"init","-q"],timeout:20)
        XCTAssertEqual(git.status,0)
        try Data(".build/\n".utf8).write(to:root.appendingPathComponent(".gitignore"))
        let old = Date(timeIntervalSinceNow:-172_800)
        var destinations = [String:URL]()
        for i in 0..<5 {
            let project = root.appendingPathComponent("package-\(i)")
            let folder = project.appendingPathComponent(".build")
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            let manifest = project.appendingPathComponent("Package.swift")
            try Data("// swift-tools-version:5.10\n".utf8).write(to:manifest)
            // The smallest candidate lacks a tool-specific marker. It may be
            // examined individually, but must never enter the approved batch.
            let output = folder.appendingPathComponent(i == 0 ? "custom.txt" : "build.db")
            try Data(repeating:1,count:(i+1)*8192).write(to:output)
            for target in [manifest,output,folder] {
                try fm.setAttributes([.modificationDate:old],ofItemAtPath:target.path)
            }
            destinations[folder.path] = base.appendingPathComponent("moved-\(i)")
        }
        let ex = Explorer(directory:base.appendingPathComponent("cache"),defaults:defaults,watchChanges:false)
        ex.start(root)
        try await waitFor { ex.snapshot != nil && !ex.busy }
        let store = try XCTUnwrap(ex.index)
        ex.showingCleanup = true
        let model = ex.cleanup
        model.open(store,scope:store.root)
        try await waitFor { !model.loading && model.progress == nil }
        let items = try XCTUnwrap(model.catalog?.items)
        let plan = CleanupPlan(items:items,reviews:model.reviews)
        let proposal = CleanupProposal(plan:plan,scope:store.root,filtered:false)
        let batch = CleanupBatch()
        await batch.prepare(proposal,store:store)
        guard items.count == 5, plan.permits.count == 4, batch.prepared?.count == 4 else {
            throw IndexError(model.issue ?? "Expected five candidates and four generated outputs")
        }
        XCTAssertEqual(batch.prepared?.map(\.item.id),items.prefix(4).map(\.id))
        XCTAssertEqual(model.reviews[items[4].id]?.assessment.risk,.candidate)
        XCTAssertEqual(model.reviews[items[4].id]?.batchEligible,false)
        return Fixture(explorer:ex,store:store,batch:batch,proposal:proposal,items:items,destinations:destinations)
    }

    func testOnlyConfirmedSubsetMovesAndLiveChangeSkipsOneWithoutStoppingOthers() async throws {
        let f = try await fixture()
        defer { f.close() }
        let model = f.explorer.cleanup
        let first = f.items[0], changed = f.items[1], last = f.items[2], untouched = f.items[3]
        let sibling = try XCTUnwrap(model.reviews[untouched.id])
        let before = try f.store.page(f.store.root)
        let destinations = f.destinations
        let selected: Set<String> = [first.id,changed.id,last.id]
        await f.batch.run(f.proposal,selected:selected,destination:.trash,explorer:f.explorer,store:f.store) { url in
            guard url.path == first.id || url.path == last.id else {
                XCTFail("Unexpected move")
                throw IndexError("Unapproved or changed fixture")
            }
            try FileManager.default.moveItem(at:url,to:XCTUnwrap(destinations[url.path]))
            if url.path == first.id {
                // No FSEvents in this fixture. The final validation alone must
                // catch this edit after the user has confirmed the selection.
                let output = URL(fileURLWithPath:changed.id).appendingPathComponent("build.db")
                try Data(repeating:2,count:4*8192).write(to:output)
            }
        }
        let result = try XCTUnwrap(f.batch.outcome)
        XCTAssertEqual(result.requested,3)
        XCTAssertEqual(result.completed.map(\.id),[first.id,last.id])
        XCTAssertEqual(result.skipped.map(\.path),[changed.id])
        XCTAssertEqual(result.stopped,0)
        XCTAssertEqual(result.receipt.bytes,first.bytes + last.bytes)
        XCTAssertEqual(result.receipt.estimate?.bytes,first.bytes + last.bytes)
        XCTAssertFalse(result.receipt.permanent)
        XCTAssertEqual(f.explorer.lastMove?.id,result.receipt.id)
        XCTAssertNil(result.indexWarning)
        XCTAssertNil(f.batch.issue)
        XCTAssertEqual(f.batch.processed,3)
        XCTAssertFalse(f.batch.running || f.batch.indexing || f.explorer.busy)
        XCTAssertTrue(f.explorer.showingCleanup)
        XCTAssertEqual(model.catalogReads,1)
        XCTAssertNil(model.reviews[changed.id])
        XCTAssertNil(model.displayedReview(changed)?.permit)
        XCTAssertEqual(model.reviews[untouched.id]?.inspectedAt,sibling.inspectedAt)
        XCTAssertEqual(model.reviews[untouched.id]?.permit?.signature,sibling.permit?.signature)
        let remaining = Set([changed.id,untouched.id,f.items[4].id])
        XCTAssertEqual(Set(try XCTUnwrap(model.catalog?.items).map(\.id)),remaining)
        XCTAssertEqual(Set(try CleanupCatalog.load(f.store,scope:f.store.root).items.map(\.id)),remaining)
        for item in f.items {
            XCTAssertEqual(FileManager.default.fileExists(atPath:item.id),remaining.contains(item.id))
            let target = try XCTUnwrap(destinations[item.id])
            XCTAssertEqual(FileManager.default.fileExists(atPath:target.path),!remaining.contains(item.id))
        }
        let after = try f.store.page(f.store.root)
        XCTAssertEqual(before.total - after.total,result.receipt.bytes)
        XCTAssertEqual(Set(after.details.changes.filter(\.removed).map(\.path)),[first.id,last.id])
        try await waitFor { f.explorer.snapshot?.total == after.total }
    }

    func testStopAfterFirstMoveCommitsProgressAndCannotRunTwice() async throws {
        let f = try await fixture()
        defer { f.close() }
        let batch = f.batch, first = f.items[0]
        let destinations = f.destinations
        let selected = Set(f.items.prefix(4).map(\.id))
        // Synchronous MainActor publication avoids relying on wall-clock delays.
        let observation = batch.$processed.sink { if $0 == 1 { batch.stop() } }
        defer { observation.cancel() }
        await batch.run(f.proposal,selected:selected,destination:.trash,explorer:f.explorer,store:f.store) { url in
            XCTAssertEqual(url.path,first.id)
            try FileManager.default.moveItem(at:url,to:XCTUnwrap(destinations[url.path]))
        }
        let result = try XCTUnwrap(batch.outcome)
        XCTAssertEqual(result.requested,4)
        XCTAssertEqual(result.completed.map(\.id),[first.id])
        XCTAssertEqual(result.stopped,3)
        XCTAssertTrue(result.skipped.isEmpty)
        XCTAssertNil(result.indexWarning)
        XCTAssertEqual(result.receipt.bytes,first.bytes)
        XCTAssertFalse(try f.store.hasDirectory(first.id))
        XCTAssertFalse(batch.running || f.explorer.busy)
        await batch.run(f.proposal,selected:selected,destination:.trash,explorer:f.explorer,store:f.store) { _ in
            XCTFail("Completed confirmation was reused")
        }
        XCTAssertEqual(batch.outcome?.receipt.id,result.receipt.id)
        XCTAssertEqual(batch.processed,1)
        for item in f.items.dropFirst() {
            XCTAssertTrue(try f.store.hasDirectory(item.id))
            XCTAssertTrue(FileManager.default.fileExists(atPath:item.id))
            XCTAssertNotNil(f.explorer.cleanup.reviews[item.id]?.permit)
        }
        let page = try f.store.page(f.store.root)
        try await waitFor { f.explorer.snapshot?.total == page.total }
    }

    func testPermanentBatchReportsExactlyTheFoldersRemoved() async throws {
        let f = try await fixture()
        defer { f.close() }
        let approved = try XCTUnwrap(f.batch.prepared)
        let selection = Set(approved.map(\.item.id))
        let forecast = try XCTUnwrap(f.batch.estimate(for:selection))
        XCTAssertEqual(forecast.bytes,approved.reduce(0) { $0 + $1.item.bytes })
        await f.batch.run(f.proposal,selected:selection,destination:.erase,explorer:f.explorer,store:f.store)
        let result = try XCTUnwrap(f.batch.outcome)
        XCTAssertTrue(result.receipt.permanent)
        XCTAssertEqual(result.receipt.estimate,forecast)
        XCTAssertNotNil(result.receipt.delta)
        XCTAssertEqual(result.completed.count,4)
        XCTAssertTrue(result.skipped.isEmpty)
        for item in f.items {
            XCTAssertEqual(FileManager.default.fileExists(atPath:item.id),!selection.contains(item.id))
        }
    }

    func testUnpreparedSelectionIsRejectedBeforeAnyMove() async throws {
        let f = try await fixture()
        defer { f.close() }
        let selected: Set<String> = [f.items[0].id,f.items[4].id]
        await f.batch.run(f.proposal,selected:selected,destination:.trash,explorer:f.explorer,store:f.store) { _ in
            XCTFail("Selection expanded beyond prepared rows")
        }
        XCTAssertNotNil(f.batch.issue)
        XCTAssertNil(f.batch.outcome)
        XCTAssertNil(f.explorer.lastMove)
        XCTAssertFalse(f.explorer.busy)
        XCTAssertEqual(f.batch.processed,0)
        XCTAssertEqual(f.explorer.cleanup.completedCount,5)
    }
}
