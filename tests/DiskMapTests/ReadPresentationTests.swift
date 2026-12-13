import Darwin
import FSQScan
import XCTest
@testable import DiskMap

final class ReadPresentationTests: XCTestCase {
    private var temp: URL!
    private var store: DiskIndex!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)
        let root = temp.appendingPathComponent("root")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        store = try DiskIndex(root:root,directory:temp.appendingPathComponent("cache"))
        try store.refresh(store.root)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at:temp) }

    func testProtectedReadsAreInformationalAndHaveNoPermissionChangingAdvice() {
        for code in [EPERM,EACCES] {
            XCTAssertEqual(ReadReason(code),.permission)
            XCTAssertFalse(ReadReason(code).advice.localizedCaseInsensitiveContains("Finder"))
            XCTAssertFalse(ReadReason(code).advice.contains("권한을 변경"))
        }
        XCTAssertTrue(ReadReason(EIO).advice.contains("백업"))
        let cache = "/Library/Application Support/Apple/AssetCache/Data"
        XCTAssertTrue(ReadProblem.managed(ScanIssue(path:cache,code:EACCES)))
        XCTAssertFalse(ReadProblem.managed(ScanIssue(path:cache,code:EIO)))
        XCTAssertFalse(ReadProblem.managed(ScanIssue(path:"/Library/Application Support/AppleX",code:EPERM)))
        let mixed = ReadFailure(scope:"/",issues:[ScanIssue(path:cache,code:EACCES),ScanIssue(path:"/device",code:EIO)])
        XCTAssertTrue(mixed.localizedDescription.contains("읽기 실패"))
    }

    func testOptionalMetadataCountsAndRetainedRecordsAreLoaded() throws {
        let db = try Database(store.url,write:true)
        try db.exec("CREATE TABLE IF NOT EXISTS retained_paths(path TEXT PRIMARY KEY, checked_ms INTEGER); CREATE TABLE IF NOT EXISTS denied_paths(path TEXT PRIMARY KEY, attempts INTEGER); DELETE FROM retained_paths; DELETE FROM denied_paths")
        let retained = try Statement(db,"INSERT INTO retained_paths VALUES(?,?)")
        try retained.bind(1,store.root + "/stale"); retained.bind(2,1_800_000_000_000); try retained.run()
        let denied = try Statement(db,"INSERT INTO denied_paths VALUES(?,?)")
        try denied.bind(1,store.root + "/blocked"); denied.bind(2,3); try denied.run()

        try ReadIssueStore.insert([ScanIssue(path:store.root + "/stale",code:EACCES),
                                   ScanIssue(path:store.root + "/io",code:EIO)],in:db)
        try db.exec("UPDATE state SET errors=2")
        let health = try store.page(store.root).readHealth
        XCTAssertEqual(health.ioFailures,1)
        XCTAssertEqual(try ReadIssueStore.problems(store).count,2)
        XCTAssertEqual(health.retained,1)
        XCTAssertEqual(health.denied,1)
        let record = try XCTUnwrap(ReadIssueStore.problems(store).first { $0.source == .retained })
        XCTAssertEqual(record.issue.path,store.root + "/stale")
        XCTAssertEqual(record.reason,.permission)
        XCTAssertNotNil(record.checkedAt)
    }

    func testLegacyUnknownKeepsSafeManualRetryScope() throws {
        try store.refresh(store.root)
        let db = try Database(store.url,write:true)
        try db.exec("INSERT INTO read_errors(path) VALUES('\(store.root)/old')")
        let record = try XCTUnwrap(ReadIssueStore.problems(store).first { $0.issue.path.hasSuffix("/old") })
        XCTAssertEqual(record.source,.legacyUnknown)
        XCTAssertEqual(record.retryPath,store.root + "/old")
    }
}
