import XCTest
import FSQScan
@testable import DiskMap

// Only the catalog uses a real (temporary) index. The review callbacks never
// launch Git/lsof or issue a trash request.
@MainActor
final class CleanupSessionTests: XCTestCase {
    private func fixture(count: Int = 3) throws -> DiskIndex {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try FileManager.default.removeItem(at:base) }
        for number in 0..<count {
            let repo = root.appendingPathComponent("work/repo\(number)")
            let build = repo.appendingPathComponent(".build")
            try FileManager.default.createDirectory(at:build,withIntermediateDirectories:true)
            try FileManager.default.createDirectory(at:repo.appendingPathComponent(".git"),withIntermediateDirectories:true)
            try Data(repeating:3,count:4096 * (number + 1)).write(to:build.appendingPathComponent("a.o"))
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

    func testOpeningInspectsOnlyLargestTenAndReopeningRestoresCompletedPass() async throws {
        let index = try fixture(count:12), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close() }
        model.open(index,scope:index.root)
        try await settled(model)
        let items = try XCTUnwrap(model.catalog?.items)
        let expected = Set(items.prefix(10).map(\.id))
        XCTAssertEqual(items.count,12)
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(Set(inspector.inspected),expected)
        XCTAssertEqual(inspector.inspected.count,10)
        XCTAssertEqual(Set(model.reviews.keys),expected)
        for _ in 0..<2 {
            model.close()
            model.open(index,scope:index.root)
            try await settled(model)
            XCTAssertEqual(model.restored,expected)
            XCTAssertEqual(model.reviews.values.compactMap(\.permit).count,10)
        }
        XCTAssertEqual(inspector.captures,1)
        XCTAssertEqual(inspector.inspected.count,10)
        XCTAssertEqual(model.catalogReads,1)
    }

    func testOnlyChangedCandidateIsRecheckedAndUnrelatedScopeIsIgnored() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:inspector.inspect)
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
        let model = CleanupModel(capture:inspector.capture,inspect:inspector.inspect)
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
        model.close()
        model.open(index,scope:index.root)
        try await settled(model)
        XCTAssertTrue(model.restored.isEmpty)
        XCTAssertEqual(model.reviews.count,3)
        XCTAssertEqual(inspector.captures,3)
    }

    func testCloseRejectsLateResultsEvenAfterReopeningSameScope() async throws {
        let index = try fixture(count:1), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:inspector.inspect)
        defer { model.close(); inspector.resume() }
        inspector.pauseNext()
        model.open(index,scope:index.root)
        try await waitUntil { inspector.waiting }
        model.close()
        XCTAssertNil(model.progress)
        model.open(index,scope:index.root)
        inspector.resume()
        try await waitUntil { !inspector.waiting }
        try await settled(model)
        XCTAssertEqual(inspector.captures,2)
        XCTAssertEqual(model.reviews.values.first?.assessment.reason,"pass 2")
        XCTAssertEqual(model.catalogReads,1)
    }

    func testExplicitRowRefreshPatchesCatalogAndReviewsOnlyThatRow() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:inspector.inspect)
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

    func testMovedItemDisappearsWithoutGlobalQueryOrLostSiblingReviews() async throws {
        let index = try fixture(), inspector = SessionInspector()
        let model = CleanupModel(capture:inspector.capture,inspect:inspector.inspect)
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
    private var passes = 0, paths = [String]()
    private var pause = false, blocked = false
    var captures: Int { lock.withLock { passes } }
    var inspected: [String] { lock.withLock { paths } }
    var waiting: Bool { lock.withLock { blocked } }
    func pauseNext() { lock.withLock { pause = true } }
    func resume() { gate.signal() }

    func capture() throws -> CleanupProbe {
        lock.withLock { passes += 1 }
        return try CleanupProbe(lsofOutput:Data("p1\0\nfcwd\0n/unrelated\0\n".utf8))
    }

    func inspect(_ item: CleanupItem, _ index: DiskIndex, _ probe: CleanupProbe,
                 _ devices: [String:SimulatorState]) throws -> CleanupReview {
        let (pass,shouldWait) = lock.withLock {
            paths.append(item.id)
            defer { pause = false }
            if pause { blocked = true }
            return (passes,pause)
        }
        if shouldWait {
            defer { lock.withLock { blocked = false } }
            guard gate.wait(timeout:.now() + 5) == .success else { throw IndexError("Inspector gate timed out") }
        }
        return CleanupReview(assessment:.init(risk:.candidate,reason:"pass \(pass)"),
                             permit:CleanupPermit(item:item,signature:Data([1,2,3])))
    }
}
