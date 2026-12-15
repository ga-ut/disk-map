import Foundation
import XCTest
@testable import DiskMap

/// Opt-in on a Mac that already has a startup map. No indexing, moves or path logging.
@MainActor
final class CleanupBenchmarkTests: XCTestCase {
    func testReopenExistingMap() async throws {
        let mode = ProcessInfo.processInfo.environment["FSQ_CLEANUP_BENCHMARK"]
        guard mode == "1" || mode == "full" else {
            throw XCTSkip("Set FSQ_CLEANUP_BENCHMARK=1 to time a local saved startup map")
        }
        let cache = FileManager.default.urls(for:.cachesDirectory, in:.userDomainMask)[0]
            .appendingPathComponent("com.ga-ut.fsq.diskmap")
        let store = try DiskIndex(root:URL(fileURLWithPath:"/"),directory:cache)
        guard try store.hasMap() else { throw XCTSkip("No existing startup map") }
        let page = try store.page(store.root)
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let model = CleanupModel(persist:false)
        defer { model.detach() }
        let start = now()
        model.open(store,scope:store.root)
        while model.loading && now() - start < 90 { try await Task.sleep(nanoseconds:2_000_000) }
        let classified = now()
        let catalog = try XCTUnwrap(model.catalog)
        // Limit the live benchmark to the first visible results. The queue can
        // publish several items at once, so report the actual sample size.
        let full = mode == "full"
        let minimum = full ? catalog.items.count : min(10,catalog.items.count)
        while model.completedCount < minimum && model.progress != nil && now() - start < (full ? 600 : 120) {
            try await Task.sleep(nanoseconds:full ? 50_000_000 : 2_000_000)
        }
        if full { XCTAssertNil(model.progress) }
        model.cancel()
        XCTAssertNil(model.issue)
        let checked = now(), count = model.reviews.count
        XCTAssertGreaterThanOrEqual(count,minimum)
        if full {
            let eligible = catalog.items.filter(model.isCandidate).count
            var timed = [Double]()
            for _ in 0..<21 {
                let began = now()
                let matches = catalog.items.filter(model.isCandidate)
                timed.append((now()-began)*1000)
                XCTAssertEqual(matches.count,eligible)
            }
            model.expire(now:Date(timeIntervalSinceNow:601))
            XCTAssertEqual(catalog.items.filter(model.isCandidate).count,eligible)
            XCTAssertFalse(model.reviews.values.contains { $0.permit != nil })
            XCTAssertNil(model.progress)
            print("CLEANUP_BENCH full=\(count) candidate_count=\(eligible) filter_ms=\(timed.sorted()[10])")
        }
        model.close()
        var openTimes = [Double]()
        for _ in 0..<5 {
            let began = now()
            model.open(store,scope:store.root)
            openTimes.append((now() - began) * 1000)
            XCTAssertFalse(model.loading)
            XCTAssertEqual(model.restored.count,model.completedCount)
            XCTAssertLessThanOrEqual(model.completedCount,count)
            XCTAssertNil(model.progress)
            model.close()
        }
        XCTAssertEqual(model.catalogReads,1)
        var reloadTimes = [Double]()
        for _ in 0..<3 {
            let elapsed = try await Task.detached {
                let began = ProcessInfo.processInfo.systemUptime
                _ = try CleanupCatalog.load(store,scope:store.root)
                return (ProcessInfo.processInfo.systemUptime - began) * 1000
            }.value
            reloadTimes.append(elapsed)
        }
        print("CLEANUP_BENCH rows=\(page.files+page.folders) items=\(catalog.items.count) checked=\(count) " +
              "classify_ms=\((classified-start)*1000) check_ms=\((checked-classified)*1000) " +
              "reopen_ms=\(openTimes.sorted()) reload_ms=\(reloadTimes.sorted())")
    }
}
