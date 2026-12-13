import Darwin
import FSQScan
import XCTest
@testable import DiskMap

final class ReadIssueTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var store: DiskIndex!
    private var a: String { store.root + "/A%_" }
    private var b: String { a + "-sibling" }

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let root = temp.appendingPathComponent("sample")
        try fm.createDirectory(at:root, withIntermediateDirectories:true)
        store = try DiskIndex(root:root, directory: temp.appendingPathComponent("cache"))
        for path in [a,b] {
            try fm.createDirectory(atPath:path + "/nested",withIntermediateDirectories:true)
            try Data([1,2,3]).write(to:URL(fileURLWithPath:path + "/nested/test"))
        }
    }

    override func tearDownWithError() throws {
        for path in [a,b] { try? allow(path + "/nested") }
        try fm.removeItem(at:temp)
    }

    private func allow(_ path:String) throws { try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:path) }
    private func block(_ path:String) throws { try fm.setAttributes([.posixPermissions:0],ofItemAtPath:path) }

    func testReasonGroupsAndAdvice() {
        for (code,expected): (Int32,ReadReason) in [(EPERM,.permission), (EACCES,.permission), (ENOENT,.changed),
                (ESTALE,.changed), (EBUSY,.temporary), (ETIMEDOUT,.temporary), (EIO,.io),
                (EILSEQ,.invalid), (ENAMETOOLONG,.invalid), (0,.unknown)] {
            XCTAssertEqual(ReadReason(code),expected)
            XCTAssertFalse(expected.advice.isEmpty)
        }
    }

    func testScopedProblemsPersistAndRetryLeavesSiblingAndTotalsIntact() throws {
        try block(a + "/nested"); try block(b + "/nested")
        try store.refresh(store.root)
        let page = try store.page(a)
        XCTAssertEqual(page.readHealth.local,1)
        XCTAssertEqual(page.readHealth.indexed,2)
        XCTAssertEqual(page.readHealth.legacy,0)
        let found = try ReadIssueStore.problems(store)
        XCTAssertEqual(found.map(\.reason),[.permission,.permission])
        let first = try XCTUnwrap(found.first { $0.issue.path == self.a + "/nested" })
        try allow(a + "/nested")
        try store.refresh(XCTUnwrap(first.retryPath))
        let clean = try store.page(a)
        XCTAssertEqual(clean.readHealth.local,0)
        XCTAssertTrue(clean.readHealth.checked)
        XCTAssertGreaterThan(clean.total,page.total)
        XCTAssertEqual(try store.page(b).readHealth.local,1)
        let residual = try ReadIssueStore.problems(store)
        XCTAssertEqual(residual.map(\.issue.path),[b + "/nested"])
        XCTAssertEqual(residual.first?.reason,.permission)
        try allow(b + "/nested")
        try store.refresh(b)
        XCTAssertTrue(try ReadIssueStore.problems(store).isEmpty)
        XCTAssertEqual(try store.page(store.root).errors,0)
        let count = try Statement(Database(store.url,write:false),"SELECT count(*) FROM read_issue_codes")
        XCTAssertTrue(try count.next())
        XCTAssertEqual(count.int(0),0)
    }

    func testUncommittedFailureAppearsOnlyInTheAttemptAndClearsOnRecovery() throws {
        try store.refresh(store.root)
        let first = try store.page(a)
        try block(a + "/nested")
        let blockedScope = a + "/nested"
        var attempts = ReadAttempts()
        XCTAssertThrowsError(try store.refresh(blockedScope)) { error in
            XCTAssertTrue(error.localizedDescription.contains("접근 제한"))
            attempts.record(error,scope:blockedScope)
        }
        XCTAssertEqual(attempts.issues.map(\.path),[blockedScope])
        XCTAssertEqual(try store.page(a).total,first.total)
        XCTAssertTrue(try ReadIssueStore.problems(store).isEmpty)
        let retry = try XCTUnwrap(ReadIssueStore.problems(store,attempts:attempts.issues).first)
        XCTAssertLessThan(retry.id,0)
        attempts.clear(scope:b)
        XCTAssertEqual(attempts.issues.count,1)
        try allow(blockedScope)
        let target = try XCTUnwrap(retry.retryPath)
        XCTAssertEqual(target,blockedScope)
        try store.refresh(target)
        attempts.clear(scope:target)
        XCTAssertTrue(attempts.issues.isEmpty)
    }

    func testPrePathIndexSeparatesLegacyAndVerifiesOnlyRefreshedScope() throws {
        try store.refresh(store.root)
        try Database(store.url,write:true).exec("DROP TABLE map_info; DROP TABLE checked; DROP TABLE read_errors; UPDATE state SET errors=844")
        let old = try store.page(a)
        XCTAssertFalse(old.readHealth.checked)
        XCTAssertEqual(old.readHealth.legacy,844)
        XCTAssertTrue(try ReadIssueStore.problems(store).isEmpty)
        try store.refresh(a)
        let page = try store.page(a + "/nested")
        XCTAssertTrue(page.readHealth.checked)
        XCTAssertEqual(page.readHealth.local,0)
        XCTAssertEqual(page.readHealth.indexed,0)
        XCTAssertEqual(page.readHealth.legacy,844)
        XCTAssertFalse(try store.page(b).readHealth.checked)
        try store.refresh(store.root)
        XCTAssertEqual(try store.page(b).readHealth.legacy,0)
    }

    func testPathOnlyIndexRetainsExistingEntriesAndDoesNotReuseOldCodes() throws {
        try block(a + "/nested")
        try store.refresh(store.root)
        let db = try Database(store.url,write:true)
        try db.exec("DROP TRIGGER clear_read_issue_code; DROP TABLE read_issue_codes")
        let before = try XCTUnwrap(ReadIssueStore.problems(store).first)
        XCTAssertEqual(before.reason,.unknown)
        XCTAssertEqual(before.retryPath,a + "/nested")
        try store.refresh(b)
        XCTAssertEqual(try ReadIssueStore.problems(store).first?.reason,.unknown)
        try store.refresh(store.root)
        XCTAssertEqual(try ReadIssueStore.problems(store).first?.reason,.permission)
        try db.exec("DELETE FROM read_errors")
        let oldWriter = try Statement(db,"INSERT INTO read_errors VALUES(?)")
        try oldWriter.bind(1,a + "/nested"); try oldWriter.run()
        XCTAssertEqual(try ReadIssueStore.problems(store).first?.reason,.unknown)
    }

    func testRetryNeverEscalatesToRootOrAcceptsUnusablePaths() throws {
        try store.refresh(store.root)
        let bad = [store.root,"/outside",a + "/../other",a + "//file",a + "/bad/"]
        let issues = bad.map { ScanIssue(path:$0,code:EIO) } +
            [ScanIssue(path:a,code:EILSEQ),ScanIssue(path:a + "/new/deep/file",code:EACCES)]
        let records = try ReadIssueStore.problems(store,attempts:issues)
        XCTAssertEqual(records.compactMap(\.retryPath),[a + "/new"])
        XCTAssertThrowsError(try ReadIssueStore.problems(store,cancelled:{true}))
    }
}
