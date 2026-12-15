import XCTest
import FSQScan
@testable import DiskMap

// Only the catalog uses a real (temporary) index. The review callbacks never
// launch Git/lsof or issue a trash request.
@MainActor
final class CleanupSessionTests: XCTestCase {
    private func fixture(count: Int = 3, compact: Bool = false) throws -> DiskIndex {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:base) }
        for number in 0..<count {
            let repo = root.appendingPathComponent("work/repo\(number)")
            let build = repo.appendingPathComponent(".build")
            try FileManager.default.createDirectory(at:build,withIntermediateDirectories:true)
            try FileManager.default.createDirectory(at:repo.appendingPathComponent(".git"),withIntermediateDirectories:true)
            try Data(repeating:3,count:compact ? 1 : 4096 * (number + 1)).write(to:build.appendingPathComponent("a.o"))
            if compact { try Data([1]).write(to:repo.appendingPathComponent("Package.swift")) }
        }
        let index = try DiskIndex(root:root,directory:base.appendingPathComponent("cache"))
        try index.refresh(index.root)
        return index
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !predicate() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw IndexError("Timed out waiting for cleanup session")
            }
            try await Task.sleep(nanoseconds:5_000_000)
        }
    }

    private func settled(_ model: CleanupModel) async throws {
        try await waitUntil { !model.loading && model.progress == nil }
        XCTAssertNil(model.issue)
        XCTAssertNotNil(model.catalog)
    }

    func testCandidateFilterKeeps1200ResultsAcrossExpirationAndRechecksOnlyOne() async throws {
        let index = try fixture(count:1_200,compact:true), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        let target = try XCTUnwrap(items.first)
        let original = try XCTUnwrap(model.reviews[target.id])
        XCTAssertEqual(items.count,1_200)
        XCTAssertEqual(items.filter(model.isCandidate).count,1_200)
        XCTAssertNotNil(model.nextExpiry)
        model.expire(now:Date(timeIntervalSinceNow:601))
        XCTAssertNil(model.nextExpiry)
        XCTAssertEqual(model.completedCount,1_200)
        XCTAssertTrue(model.reviews.values.allSatisfy { $0.permit == nil })
        XCTAssertEqual(model.displayedReview(target)?.inspectedAt,original.inspectedAt)
        for _ in 0..<10 {
            XCTAssertEqual(items.filter(model.isCandidate).count,1_200)
            model.focus(items)
            model.expire(now:Date(timeIntervalSinceNow:620))
        }
        XCTAssertEqual(inspector.inspected.count,1_200)
        XCTAssertEqual(inspector.captures,1)
        inspector.pauseNext()
        model.check([target])
        try await waitUntil { inspector.waiting }
        XCTAssertNil(model.reviews[target.id])
        XCTAssertEqual(model.recordedCount,1_200)
        XCTAssertEqual(model.recheckTotal,1)
        XCTAssertEqual(model.rechecked,0)
        XCTAssertEqual(items.filter(model.isCandidate).count,1_200)
        XCTAssertNil(model.displayedReview(target)?.permit)
        inspector.resume()
        try await settled(model)
        XCTAssertTrue(model.previous.isEmpty)
        XCTAssertEqual(model.reviews.values.compactMap(\.permit).count,1)
        XCTAssertNotNil(model.nextExpiry)
        XCTAssertEqual(inspector.inspected.count,1_201)
        XCTAssertEqual(inspector.captures,2)
        XCTAssertEqual(model.catalogReads,1)
        XCTAssertLessThanOrEqual(inspector.peakWorkers,2)
    }

    func testPreviousCandidateLeavesFilterOnlyAfterNewNonCandidateVerdict() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:{ item,index,probe,devices in
            let result = try inspector.inspect(item,index,probe,devices)
            if inspector.captures > 1 { return CleanupReview(assessment:.init(risk:.protected,reason:"fixture")) }
            return result
        })
        defer { model.detach(); inspector.resume() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        let target = try XCTUnwrap(items.first)
        inspector.pauseNext()
        model.changed([target.id + "/new"],index:index)
        try await waitUntil { inspector.waiting }
        XCTAssertEqual(items.filter(model.isCandidate).count,3)
        XCTAssertNil(model.displayedReview(target)?.permit)
        inspector.resume()
        try await settled(model)
        XCTAssertEqual(model.displayedReview(target)?.assessment.risk,.protected)
        XCTAssertEqual(items.filter(model.isCandidate).count,2)
        XCTAssertEqual(model.completedCount,3)
        XCTAssertTrue(model.previous.isEmpty)
    }

    func testGapRetainsCoverageAndOnlyRechecksAutomaticSuggestionsOnce() async throws {
        let index = try fixture(count:100,compact:true), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:{ item,store,probe,devices in
            var review = try inspector.inspect(item,store,probe,devices)
            review.batchEligible = item.id.hasSuffix("/repo5/.build")
            return review
        })
        defer { model.detach(); inspector.resume() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        inspector.pauseNext()
        model.changed([],index:index,lost:true)
        model.changed([index.root],index:index)
        XCTAssertEqual(model.recordedCount,100)
        XCTAssertEqual(model.completedCount,0)
        XCTAssertEqual(model.previous.count,100)
        XCTAssertTrue(model.previous.values.allSatisfy { $0.permit == nil })
        try await waitUntil { inspector.waiting }
        XCTAssertEqual(model.recheckTotal,1)
        XCTAssertEqual(model.recordedCount,100)
        XCTAssertEqual(items.filter(model.isCandidate).count,100)
        inspector.resume()
        try await settled(model)
        XCTAssertEqual(model.completedCount,1)
        XCTAssertEqual(model.previous.count,99)
        XCTAssertEqual(model.recordedCount,100)
        XCTAssertTrue(inspector.inspected.last?.hasSuffix("/repo5/.build") == true)
        model.changed([],index:index,lost:true)
        try await Task.sleep(nanoseconds:950_000_000)
        XCTAssertEqual(model.recordedCount,100)
        XCTAssertEqual(model.completedCount,0)
        XCTAssertEqual(inspector.inspected.count,101)
        XCTAssertEqual(inspector.captures,2)
        XCTAssertEqual(model.catalogReads,1)
    }

    func testGuidedStartupRechecksFreshResultsOnceAfterLateMonitorEvent() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach() }
        model.open(index,scope:index.root,guided:true)
        try await settled(model)
        model.changed([index.root],index:index)
        model.changed([],index:index,lost:true)
        XCTAssertEqual(model.previous.count,3)
        XCTAssertTrue(model.reviews.isEmpty)
        XCTAssertTrue(model.previous.values.allSatisfy { $0.permit == nil })
        try await waitUntil { model.completedCount == 3 }
        XCTAssertEqual(inspector.captures,2)
        XCTAssertEqual(model.catalogReads,1)
        model.changed([index.root],index:index)
        try await Task.sleep(nanoseconds:900_000_000)
        XCTAssertEqual(inspector.captures,2)
        XCTAssertTrue(model.reviews.isEmpty)
        XCTAssertEqual(model.previous.count,3)
    }

    func testGuidedStartupNeverRestartsLargeCatalogAfterGap() async throws {
        let index = try fixture(count:100,compact:true), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach() }
        model.open(index,scope:index.root,guided:true)
        try await settled(model)
        model.changed([],index:index,lost:true)
        try await Task.sleep(nanoseconds:900_000_000)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertTrue(model.reviews.isEmpty)
        XCTAssertEqual(model.previous.count,100)
    }

    func testCoveringEventCancelsScheduledRetryWithoutStartingAnotherFullPass() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach() }
        model.open(index,scope:index.root + "/work")
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        XCTAssertEqual(items.count,3)
        model.changed([items[0].id],index:index)
        model.changed([index.root],index:index)
        model.changed([index.root + "/work"],index:index)
        try await Task.sleep(nanoseconds:900_000_000)
        XCTAssertTrue(model.reviews.isEmpty)
        XCTAssertEqual(items.filter(model.isCandidate).count,3)
        XCTAssertTrue(items.allSatisfy { model.displayedReview($0)?.permit == nil })
        XCTAssertEqual(inspector.captures,1)
        model.resume()
        try await settled(model)
        XCTAssertEqual(model.completedCount,3)
        XCTAssertTrue(model.previous.isEmpty)
    }

    func testExpirationDoesNotRemovePersistedSignaturesDuringLaterSaves() async throws {
        let index = try fixture(compact:true), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:{ item,_,_,_ in
            CleanupReview(assessment:.init(risk:.candidate,reason:"fixture"),
                          permit:CleanupPermit(item:item,signature:Data(repeating:1,count:32)),
                          modified:Date(timeIntervalSinceNow:-172_800))
        })
        defer { model.detach() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        XCTAssertEqual(items.count,3)
        let date = model.reviews[items[1].id]?.inspectedAt
        model.expire(now:Date(timeIntervalSinceNow:601))
        model.cancel()
        model.changed([items[0].id],index:index)
        model.flushForExit()
        let restored = await CleanupHistory(index:index) { _,_ in [] }
            .restore(items:items,probe:try inspector.capture())
        XCTAssertEqual(Set(restored.keys),Set(items.dropFirst().map(\.id)))
        XCTAssertEqual(restored[items[1].id]?.inspectedAt,date)
        XCTAssertEqual(items.filter(model.isCandidate).count,3)
        XCTAssertNil(model.displayedReview(items[0])?.permit)
    }

    func testOpeningInspectsAllBeyondFirstTenAndReopeningRestoresCompletedPass() async throws {
        let index = try fixture(count:12), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        let expected = Set(items.map(\.id))
        XCTAssertEqual(items.count,12)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(Set(inspector.inspected),expected)
        XCTAssertEqual(inspector.inspected.count,12)
        XCTAssertEqual(Set(model.reviews.keys),expected)
        XCTAssertEqual(model.completedCount,12)
        XCTAssertEqual(model.totalCount,12)
        XCTAssertEqual(model.remainingCount,0)
        XCTAssertLessThanOrEqual(inspector.peakWorkers,2)
        for _ in 0..<2 {
            model.close()
            model.open(index,scope:index.root)
            try await settled(model)
            XCTAssertEqual(model.restored,expected)
            XCTAssertEqual(model.reviews.values.compactMap(\.permit).count,12)
        }
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(inspector.inspected.count,12)
        XCTAssertEqual(model.catalogReads,1)
    }

    func testOnlyChangedCandidateIsRecheckedAndUnrelatedScopeIsIgnored() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close() }
        let scope = index.root + "/work"
        model.open(index,scope:scope)
        try await settled(model)
        let target = try XCTUnwrap(model.catalog?.items.first)
        let initial = Set(model.reviews.keys)
        model.indexChanged(index.root + "/work-copy",index:index)
        XCTAssertEqual(Set(model.reviews.keys),initial)
        XCTAssertEqual(model.catalogReads,1)
        model.close()
        model.changed([target.id + "/a.o"],index:index)
        model.open(index,scope:scope)
        try await settled(model)
        XCTAssertEqual(model.restored,initial.subtracting([target.id]))
        XCTAssertEqual(Set(model.reviews.keys),initial)
        XCTAssertEqual(inspector.inspected.count,4)
        XCTAssertEqual(inspector.inspected.last,target.id)
        XCTAssertEqual(inspector.captures,2)
        XCTAssertEqual(model.catalogReads,1)
    }

    func testLostEventsInvalidateCompletedAndInFlightReviews() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close(); inspector.resume() }
        model.open(index,scope:index.root)
        try await settled(model)
        let target = try XCTUnwrap(model.catalog?.items.first)
        inspector.pauseNext()
        model.check([target])
        try await waitUntil { inspector.waiting }
        XCTAssertEqual(model.reviews.count,2)
        model.changed([],index:index,lost:true)
        inspector.resume()
        try await settled(model)
        XCTAssertTrue(model.reviews.isEmpty)
        let items = try XCTUnwrap(model.catalog?.items)
        XCTAssertEqual(items.filter(model.isCandidate).count,3)
        XCTAssertTrue(items.allSatisfy { model.displayedReview($0)?.permit == nil })
        model.changed([],index:index,lost:true)
        model.focus(items)
        try await Task.sleep(nanoseconds:850_000_000)
        XCTAssertEqual(inspector.captures,2)
        model.close()
        model.open(index,scope:index.root)
        try await settled(model)
        XCTAssertTrue(model.restored.isEmpty)
        XCTAssertEqual(model.reviews.count,3)
        XCTAssertEqual(inspector.captures,3)
    }

    func testCloseContinuesPassAndReopeningDoesNotDuplicateWork() async throws {
        let index = try fixture(count:1), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close(); inspector.resume() }
        inspector.pauseNext()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        model.close()
        XCTAssertNotNil(model.progress)
        model.open(index,scope:index.root)
        inspector.resume()
        try await waitUntil { !inspector.waiting }
        try await settled(model)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(model.reviews.values.first?.assessment.reason,"pass 1")
        XCTAssertEqual(model.catalogReads,1)
    }

    func testClosingWhileClassifyingStillFinishesEntireQueueWithoutAnotherOpen() async throws {
        let index = try fixture(count:15), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        model.open(index,scope:index.root)
        model.close()
        try await settled(model)
        XCTAssertEqual(model.completedCount,15)
        XCTAssertEqual(inspector.inspected.count,15)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertLessThanOrEqual(inspector.peakWorkers,2)
    }

    func testPauseRejectsLateResultsAndSurvivesCloseUntilResumed() async throws {
        let index = try fixture(count:12), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        inspector.pauseCapture()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        model.cancel()
        model.close()
        model.open(index,scope:index.root)
        model.focus(try XCTUnwrap(model.catalog?.items))
        inspector.resume()
        try await waitUntil { !inspector.waiting }
        XCTAssertTrue(model.paused)
        XCTAssertNil(model.progress)
        XCTAssertTrue(inspector.inspected.isEmpty)
        XCTAssertEqual(model.remainingCount,12)
        model.check([try XCTUnwrap(model.catalog?.items.last)])
        try await settled(model)
        XCTAssertTrue(model.paused)
        XCTAssertEqual(model.completedCount,1)
        XCTAssertEqual(inspector.inspected.count,1)
        model.resume()
        try await settled(model)
        XCTAssertEqual(model.remainingCount,0)
        XCTAssertEqual(inspector.inspected.count,12)
        XCTAssertFalse(model.paused)
    }

    func testExplicitPriorityDoesNotCancelOrDuplicatePendingRows() async throws {
        let index = try fixture(count:20), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        inspector.pauseCapture()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        let small = try XCTUnwrap(model.catalog?.items.last)
        inspector.expectedFirst(small.id)
        model.check([small])
        model.check([small])
        inspector.resume()
        try await settled(model)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(inspector.inspected.count,20)
        XCTAssertEqual(Set(inspector.inspected).count,20)
        XCTAssertTrue(inspector.inspected.prefix(2).contains(small.id))
        XCTAssertLessThanOrEqual(inspector.peakWorkers,2)
    }

    func testFailedOpenFileProbeCanResumeWithoutRepeatingCatalogRead() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:{
            if inspector.captures == 0 {
                _ = try inspector.capture()
                throw IndexError("fixture probe failure")
            }
            return try inspector.capture()
        },inspect:inspector.inspect)
        defer { model.detach() }
        model.open(index,scope:index.root)
        try await waitUntil { !model.loading && model.progress == nil }
        XCTAssertNotNil(model.issue)
        XCTAssertEqual(model.remainingCount,3)
        XCTAssertTrue(inspector.inspected.isEmpty)
        model.resume()
        try await settled(model)
        XCTAssertEqual(model.catalogReads,1)
        XCTAssertEqual(model.completedCount,3)
        XCTAssertEqual(inspector.captures,2)
    }

    func testUnrelatedAutomaticRefreshDoesNotRestartHiddenInspection() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        inspector.pauseNext()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        model.close()
        model.indexChanged(index.root + "/work/unrelated",index:index)
        inspector.resume()
        try await settled(model)
        XCTAssertEqual(model.catalogReads,1)
        XCTAssertEqual(inspector.inspected.count,3)
        model.open(index,scope:index.root)
        try await settled(model)
        XCTAssertEqual(model.catalogReads,2)
        XCTAssertEqual(inspector.inspected.count,3)
    }

    func testChangedDuringInspectionRetriesOnceAndThenWaitsForManualResume() async throws {
        let index = try fixture(count:1), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        inspector.pauseNext()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        let target = try XCTUnwrap(model.catalog?.items.first)
        let paths = [target.id + "/a.o",target.id + "/b.o"]
        model.changed(paths,index:index)
        model.changed(paths,index:index)
        model.close()
        inspector.resume()
        try await waitUntil { model.completedCount == 1 }
        try await settled(model)
        XCTAssertEqual(model.reviews[target.id]?.assessment.reason,"pass 2")
        model.changed(paths,index:index)
        try await Task.sleep(nanoseconds:900_000_000)
        XCTAssertEqual(model.remainingCount,1)
        XCTAssertEqual(inspector.inspected.count,2)
        model.focus([target])
        try await Task.sleep(nanoseconds:350_000_000)
        XCTAssertEqual(inspector.inspected.count,2)
        XCTAssertTrue(model.isCandidate(target))
        XCTAssertNil(model.displayedReview(target)?.permit)
        model.resume()
        try await settled(model)
        XCTAssertEqual(model.completedCount,1)
        XCTAssertEqual(inspector.inspected.count,3)
    }

    func testDetachingOldIndexRejectsLateResultsWhenOpeningAnotherMap() async throws {
        let first = try fixture(count:1), second = try fixture(count:2)
        let inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        inspector.pauseNext()
        model.open(first,scope:first.root)
        try await waitUntil { inspector.waiting }
        model.detach()
        model.open(second,scope:second.root)
        inspector.resume()
        try await settled(model)
        XCTAssertEqual(model.completedCount,2)
        XCTAssertTrue(model.reviews.keys.allSatisfy { DiskIndex.contained($0,in:second.root) })
        XCTAssertLessThanOrEqual(inspector.peakWorkers,2)
    }

    func testExitFlushWritesStableResultsAndOmitsInvalidatedRows() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:{ _,_,_,_ in
            CleanupReview(assessment:.init(risk:.protected,reason:"fixture"))
        })
        defer { model.detach() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        model.cancel()
        model.changed([items[0].id],index:index)
        model.flushForExit()
        let saved = await CleanupHistory(index:index) { _,_ in [] }
            .restore(items:items,probe:try inspector.capture())
        XCTAssertEqual(Set(saved.keys),Set(items.dropFirst().map(\.id)))
    }

    func testExplicitRowRefreshPatchesCatalogAndReviewsOnlyThatRow() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close() }
        model.open(index,scope:index.root)
        try await settled(model)
        let target = try XCTUnwrap(model.catalog?.items.first)
        let remaining = Set(model.reviews.keys).subtracting([target.id])
        try Data(repeating:7,count:16384).write(to:URL(fileURLWithPath:target.id + "/b.o"))
        try index.refresh(target.id)
        model.indexChanged(target.id,index:index)
        try await settled(model)
        let refreshed = try XCTUnwrap(model.catalog?.items.first(where:{ $0.id == target.id }))
        XCTAssertEqual(refreshed.files,target.files + 1)
        XCTAssertGreaterThan(refreshed.bytes,target.bytes)
        XCTAssertEqual(model.reviews[target.id]?.permit?.item.files,refreshed.files)
        XCTAssertEqual(model.restored,remaining)
        XCTAssertEqual(inspector.inspected.count,4)
        XCTAssertEqual(inspector.inspected.last,target.id)
        XCTAssertEqual(model.catalogReads,1)
    }

    func testInterruptedPartialRefreshResumesBackgroundQueueUnlessPaused() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.detach(); inspector.resume() }
        inspector.pauseCapture()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        model.pauseForRefresh()
        model.close()
        model.refreshInterrupted()
        inspector.resume()
        try await settled(model)
        XCTAssertEqual(model.completedCount,3)
        XCTAssertEqual(inspector.inspected.count,3)
        model.cancel()
        model.pauseForRefresh()
        model.changed([try XCTUnwrap(model.catalog?.items.first?.id)],index:index)
        model.refreshInterrupted()
        XCTAssertTrue(model.paused)
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.remainingCount,1)
    }

    func testMovedItemDisappearsWithoutGlobalQueryOrLostSiblingReviews() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(persist:false,capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close() }
        model.open(index,scope:index.root)
        try await settled(model)
        let target = try XCTUnwrap(model.catalog?.items.first)
        let remaining = Set(model.reviews.keys).subtracting([target.id])
        // Simulate the completed filesystem operation within this fixture.
        let parked = index.directory.deletingLastPathComponent().appendingPathComponent("parked")
        try FileManager.default.moveItem(at:URL(fileURLWithPath:target.id),to:parked)
        model.moved(target,index:index)
        XCTAssertEqual(model.movedCount,1)
        XCTAssertEqual(model.movedBytes,target.bytes)
        XCTAssertEqual(Set(model.reviews.keys),remaining)
        XCTAssertNil(model.displayedReview(target))
        try index.refresh(target.id)
        model.indexChanged(target.id,index:index)
        try await settled(model)
        model.close()
        model.open(index,scope:index.root)
        try await settled(model)
        XCTAssertEqual(Set(try XCTUnwrap(model.catalog?.items).map(\.id)),remaining)
        XCTAssertEqual(model.restored,remaining)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(inspector.inspected.count,3)
        XCTAssertEqual(model.catalogReads,1)
    }
}

private final class SessionInspector: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value:0)
    private let priority = DispatchSemaphore(value:0)
    private var expected: String?
    private var passes = 0, paths = [String]()
    private var pause = false, blocked = false, pauseProbe = false
    private var workers = 0, peak = 0
    var captures: Int { lock.withLock { passes } }
    var inspected: [String] { lock.withLock { paths } }
    var waiting: Bool { lock.withLock { blocked } }
    var peakWorkers: Int { lock.withLock { peak } }
    func pauseNext() { lock.withLock { pause = true } }
    func pauseCapture() { lock.withLock { pauseProbe = true } }
    func expectedFirst(_ path: String) { lock.withLock { expected = path } }
    func resume() { gate.signal() }

    func capture() throws -> CleanupProbe {
        if lock.withLock({ () -> Bool in
            passes += 1
            blocked = pauseProbe
            pauseProbe = false
            return blocked
        }) {
            defer { lock.withLock { blocked = false } }
            guard gate.wait(timeout:.now() + 5) == .success else { throw IndexError("Probe gate timed out") }
        }
        return try CleanupProbe(lsofOutput:Data("p1\0\nfcwd\0n/unrelated\0\n".utf8))
    }

    func inspect(_ item: CleanupItem, _ index: DiskIndex, _ probe: CleanupProbe,
                 _ devices: [String:SimulatorState]) throws -> CleanupReview {
        let (pass,shouldWait,expected) = lock.withLock {
            paths.append(item.id)
            workers += 1
            peak = max(workers,peak)
            defer { pause = false }
            if pause { blocked = true }
            return (passes,pause,self.expected)
        }
        defer { lock.withLock { workers -= 1 } }
        // Swift task groups do not guarantee start order. Let the first two
        // submissions enter the inspector before either can drain the queue.
        if let expected {
            if expected == item.id {
                lock.withLock { self.expected = nil }
                priority.signal()
            } else {
                _ = priority.wait(timeout:.now() + 1)
            }
        }
        if shouldWait {
            defer { lock.withLock { blocked = false } }
            guard gate.wait(timeout:.now() + 5) == .success else { throw IndexError("Inspector gate timed out") }
        }
        return CleanupReview(assessment:.init(risk:.candidate,reason:"pass \(pass)"),
                             permit:CleanupPermit(item:item,signature:Data([1,2,3])))
    }
}
