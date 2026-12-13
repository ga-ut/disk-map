import XCTest
import Darwin
import FSQScan

final class ScanIssueTests: XCTestCase {
    func testMissingRootPreservesErrnoAndPath() {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let result = scan([path])
        XCTAssertEqual(result.errors, 1)
        XCTAssertEqual(result.errorPaths, [path])
        XCTAssertEqual(result.issues, [ScanIssue(path: path, code: ENOENT)])
    }

    func testUnreadableDirectoryUsesCapturedOpenError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let blocked = root.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path); try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)

        let result = scan([root.path], threads: 1)
        if result.issues.contains(where: { $0.path == blocked.path }) {
            XCTAssertTrue(result.issues.contains(ScanIssue(path: blocked.path, code: EACCES)))
            XCTAssertTrue(result.unreadableDirectories.contains(blocked.path))
            XCTAssertTrue(result.errorPaths.contains(blocked.path))
        } else {
            // Some test runners execute as a privileged user and can still open mode-000 directories.
            XCTAssertEqual(geteuid(), 0)
        }
    }
}
