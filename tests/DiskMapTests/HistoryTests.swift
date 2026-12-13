import XCTest
import FSQScan
@testable import DiskMap

final class HistoryTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var index: DiskIndex!
    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        for name in ["root/A/sub", "root/AB", "root/B"] {
            try fm.createDirectory(at: temp.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        index = try DiskIndex(root: temp.appendingPathComponent("root"), directory: temp.appendingPathComponent("cache"))
    }
    override func tearDownWithError() throws { try fm.removeItem(at: temp) }

    func testPartialUpdatesLeaveSiblingDatesAndErrorsAlone() throws {
        let a = index.root + "/A", b = index.root + "/AB"
        for folder in [a, b] { try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder) }
        defer { for folder in [a, b] { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) } }
        try index.refresh(index.root)
        let first = try index.page(b)
        XCTAssertEqual(first.errors, 2)
        XCTAssertNotNil(first.details.full)
        XCTAssertNil(first.details.scanned, "Never-read folders have no verified date")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: a)
        Thread.sleep(forTimeInterval: 0.01)
        try index.refresh(a)
        let reopened = try index.page(b)
        XCTAssertEqual(reopened.errors, 1)
        XCTAssertEqual(first.details.scanned, reopened.details.scanned)
        XCTAssertEqual(reopened.details.scope, a)
        XCTAssertGreaterThan(try XCTUnwrap(index.page(a + "/sub").details.scanned), try XCTUnwrap(first.details.full))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: b)
        try index.refresh(b)
        XCTAssertEqual(try index.page(b).errors, 0)
    }

    func testChangesPersistAndCancellationRollsBackHistory() throws {
        try index.refresh(index.root)
        XCTAssertFalse(try index.page(index.root).details.compared)
        let a = index.root + "/A"
        let file = URL(fileURLWithPath: a + "/sub/new")
        try Data(repeating: 7, count: 98304).write(to: file)
        try index.refresh(index.root)
        let page = try index.page(index.root)
        XCTAssertTrue(page.details.compared)
        XCTAssertEqual(page.details.changes.first { $0.path == a }?.delta, page.total)
        try fm.removeItem(at: file)
        var applying = false
        XCTAssertThrowsError(try index.refresh(a, progress: { if $0 == "변경 사항 적용 중" { applying = true } },
                                               cancelled: { applying }))
        let saved = try index.page(a)
        XCTAssertEqual(saved.details.scope, index.root)
        XCTAssertEqual(saved.total, page.total)
        try index.refresh(a)
        XCTAssertEqual(try index.page(a).details.changes.first { $0.path == a }?.delta, -page.total)
        try index.refresh(a)
        XCTAssertTrue(try index.page(a).details.changes.isEmpty)
    }

    func testLegacyReopensWithoutInventingTimestamps() throws {
        try index.refresh(index.root)
        do {
            let db = try Database(index.url, write: true)
            try db.exec("DROP TABLE map_info; DROP TABLE checked; DROP TABLE changes; DROP TABLE read_errors; DROP TABLE timings; UPDATE state SET errors=7")
        }
        XCTAssertTrue(try index.hasMap())
        XCTAssertNil(try index.page(index.root).details.full)
        try index.refresh(index.root + "/A")
        let saved = try index.page(index.root + "/B")
        XCTAssertNil(saved.details.scanned)
        XCTAssertEqual(saved.details.unknownErrors, 7)
        try index.refresh(index.root)
        XCTAssertEqual(try index.page(index.root).errors, 0)
    }

    func testOmitOnlyInvisibleNestedRows() throws {
        let a = index.root + "/A"
        try Data([1]).write(to: URL(fileURLWithPath: a + "/visible"))
        try Data().write(to: URL(fileURLWithPath: a + "/empty"))
        try index.refresh(index.root)
        XCTAssertFalse(try index.page(index.root).entries.contains { $0.name == "empty" })
        XCTAssertTrue(try index.page(a).entries.contains { $0.name == "empty" })
        XCTAssertThrowsError(try index.page(a, cancelled: { true }))
    }

    func testWorkEstimateIncludesStorageAndFinishesOnlyOnCommit() throws {
        try index.refresh(index.root)
        var reports = [IndexProgress]()
        let db = try Database(index.url, write: true)
        let timing = try RefreshProgress(db, bulk: true) { reports.append($0) }
        timing.scanning(processed: 1_000_000, baseline: 2_000_000, frontier: nil, pending: 100, elapsed: 4)
        let scan = try XCTUnwrap(reports.last)
        XCTAssertGreaterThan(try XCTUnwrap(scan.deadline).timeIntervalSinceNow, 4)
        XCTAssertTrue(scan.label(at: Date()).contains("전체 약"))
        XCTAssertFalse(scan.label(at: .distantFuture).contains("다시 계산"))
        XCTAssertTrue(scan.label(at: .distantFuture).contains("진행 중"))
        reports.removeAll()
        try index.refresh(index.root, scanProgress: { reports.append($0) })
        XCTAssertTrue(reports.contains { $0.text.contains("기존 색인 교체") })
        XCTAssertTrue(reports.dropLast().allSatisfy { ($0.fraction ?? 0) < 1 })
        XCTAssertEqual(reports.last?.fraction, 1)
        let values = reports.compactMap(\.fraction)
        XCTAssertEqual(values, values.sorted())
    }

    func testHistoryRecordsBoundedRootFoldersAndSameDayUpsert() throws {
        for n in 0..<110 { try fm.createDirectory(atPath: index.root + "/folder-\(n)", withIntermediateDirectories: false) }
        try Data(repeating: 1, count: 4096).write(to: URL(fileURLWithPath: index.root + "/A/sample"))
        try index.refresh(index.root)
        try index.refresh(index.root)
        let db = try Database(index.url, write: false)
        let count = try Statement(db, "SELECT count(*) FROM map_history WHERE day=?")
        count.bind(1, Int64(Calendar(identifier: .gregorian).startOfDay(for: Date()).timeIntervalSince1970))
        XCTAssertTrue(try count.next())
        XCTAssertEqual(count.int(0), 101)
        let root = try Statement(db, "SELECT bytes FROM map_history WHERE path=?")
        try root.bind(1, index.root)
        XCTAssertTrue(try root.next())
        XCTAssertEqual(root.int(0), try index.page(index.root).total)
    }

    func testPartialRefreshUpdatesAncestorAndDeletionAndCanRollback() throws {
        let a = index.root + "/A"
        let file = URL(fileURLWithPath: a + "/sub/large")
        try Data(repeating: 2, count: 8192).write(to: file)
        try index.refresh(index.root)
        let db = try Database(index.url, write: false)
        func historical(_ path: String) throws -> Int64 {
            let row = try Statement(db, "SELECT bytes FROM map_history WHERE path=? ORDER BY day DESC LIMIT 1")
            try row.bind(1, path); XCTAssertTrue(try row.next()); return row.int(0)
        }
        let before = try historical(index.root)
        try Data(repeating: 3, count: 16384).write(to: file)
        try index.refresh(a + "/sub")
        XCTAssertEqual(try historical(index.root), try index.page(index.root).total)
        XCTAssertGreaterThan(try historical(index.root), before)
        try fm.removeItem(at: file)
        var applying = false
        XCTAssertThrowsError(try index.refresh(a + "/sub", progress: { if $0 == "변경 사항 적용 중" { applying = true } }, cancelled: { applying }))
        XCTAssertEqual(try historical(index.root), try index.page(index.root).total)
        try index.refresh(a + "/sub")
        XCTAssertEqual(try historical(index.root), try index.page(index.root).total)
    }

    func testSparseHistoricalComparisonsAndLegacy() throws {
        try index.refresh(index.root)
        let db = try Database(index.url, write: true)
        let insert = try Statement(db, "INSERT INTO map_history(day,path,bytes) VALUES(?,?,?) ON CONFLICT(day,path) DO UPDATE SET bytes=excluded.bytes")
        let today = Int64(Calendar(identifier: .gregorian).startOfDay(for: Date()).timeIntervalSince1970)
        for (days, value) in [(1, 100), (7, 80), (30, 50)] {
            let prior = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -days, to: Date(timeIntervalSince1970: Double(today))))
            insert.bind(1, Int64(prior.timeIntervalSince1970)); try insert.bind(2, index.root + "/A"); insert.bind(3, Int64(value)); try insert.run()
        }
        insert.bind(1, today); try insert.bind(2, index.root + "/A"); insert.bind(3, 200); try insert.run()
        let page = try index.page(index.root)
        XCTAssertTrue(page.details.historyChanges.contains { $0.path == index.root + "/A" && $0.days == 1 && $0.delta == 100 })
        XCTAssertEqual(page.details.historyChanges.filter { $0.path == index.root + "/A" }.map(\.delta), [100, 120, 150])
        XCTAssertFalse(page.details.historyChanges.contains { $0.path == index.root + "/B" })
        try db.exec("DROP TABLE map_history")
        XCTAssertNoThrow(try index.page(index.root))
        XCTAssertTrue(try index.page(index.root).details.history.isEmpty)
    }

}
