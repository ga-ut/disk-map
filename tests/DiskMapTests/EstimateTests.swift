import XCTest
@testable import DiskMap

final class EstimateTests: XCTestCase {
    func testRateHandlesBurstsPausesAndInvalidCallbacks() throws {
        var pace = Pace()
        XCTAssertNil(pace.update(0,elapsed:0))
        XCTAssertEqual(try XCTUnwrap(pace.update(100,elapsed:1)),100,accuracy:0.001)
        let slow = try XCTUnwrap(pace.update(100,elapsed:3))
        XCTAssertGreaterThan(slow,0)
        XCTAssertLessThan(slow,50)
        XCTAssertGreaterThan(pace.variability,0)
        XCTAssertNil(pace.update(100,elapsed:3))
        XCTAssertNil(pace.update(200,elapsed:.infinity))
        let fast = try XCTUnwrap(pace.update(600,elapsed:4))
        XCTAssertGreaterThan(fast,slow)
        XCTAssertLessThan(fast,500)
    }

    func testVerySlowFirstBranchDoesNotSkewAnOtherwiseRepeatableWalk() {
        let bounded = RefreshProgress.blend(live:380, elapsed:3, previous:22)
        XCTAssertEqual(bounded,19,accuracy:1)
        XCTAssertEqual(RefreshProgress.blend(live:8,elapsed:14,previous:22),8,accuracy:0.01)
        XCTAssertGreaterThan(RefreshProgress.blend(live:6,elapsed:26,previous:22),0)
        XCTAssertEqual(RefreshProgress.blend(live:14,elapsed:1,previous:0),14)
    }

    func testProjectionBlendsStableCountsAndHandlesExhaustedBaseline() {
        let mixed = RefreshProgress.project(processed:100, baseline:200, frontier:300, pending:2)
        XCTAssertGreaterThan(mixed ?? 0,200)
        XCTAssertLessThan(mixed ?? 0,300)
        XCTAssertNil(RefreshProgress.project(processed:300,baseline:200,frontier:nil,pending:2))
        XCTAssertEqual(RefreshProgress.project(processed:300,baseline:200,frontier:400,pending:2),400)
        XCTAssertEqual(RefreshProgress.project(processed:80,baseline:200,frontier:nil,pending:0),80)
    }

    func testRemainingTimeIncludesLearnedStagesAndIsolatedModes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        let db = try Database(url,write:true)
        var reports = [IndexProgress]()
        _ = try RefreshProgress(db,bulk:true,report:nil)
        try db.exec("INSERT INTO stage_timings VALUES(1,\(IndexStage.search.rawValue),20000,200)")
        for bulk in [true,false] {
            let model = try RefreshProgress(db,bulk:bulk) { reports.append($0) }
            model.scanning(processed:500_000,baseline:1_000_000,frontier:nil,pending:1,elapsed:1)
        }
        let full = reports[0], partial = reports[1]
        XCTAssertGreaterThan(try XCTUnwrap(full.deadline).timeIntervalSinceNow,20)
        XCTAssertLessThan(try XCTUnwrap(partial.deadline).timeIntervalSinceNow,10)
        XCTAssertGreaterThan(full.margin,1)
        let detail = try XCTUnwrap(full.detail(at:Date()))
        for text in ["초당","완료 예상","예상 범위"] { XCTAssertTrue(detail.contains(text)) }
        XCTAssertFalse(full.label(at:.distantFuture).contains("계산"))
        XCTAssertFalse(try XCTUnwrap(full.detail(at:.distantFuture)).contains("완료 예상"))
    }
}
