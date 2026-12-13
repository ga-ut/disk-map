import Darwin
import Foundation
import XCTest
@testable import DiskMap

/// Regressions for keeping the last readable snapshot when a scan encounters
/// permission protected descendants. All permissions are changed only under a
/// disposable temporary directory.
final class RetentionTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> (URL, URL, DiskIndex) {
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let cache = temp.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return (temp, root, try DiskIndex(root: root, directory: cache))
    }

    private func permissions(_ path: String, _ mode: Int) throws {
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    private func sqlInt(_ index: DiskIndex, _ query: String, _ path: String) throws -> Int64? {
        let db = try Database(index.url, write: false)
        let table = query.contains("retained_paths") ? "retained_paths"
            : query.contains("denied_paths") ? "denied_paths" : "checked"
        let exists = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?")
        try exists.bind(1, table)
        guard try exists.next() else { return nil }
        let row = try Statement(db, query)
        try row.bind(1, path)
        return try row.next() ? row.int(0) : nil
    }

    private func checked(_ index: DiskIndex, _ path: String) throws -> Int64? {
        try sqlInt(index, "SELECT ms FROM checked WHERE path=?", path)
    }

    private func denialAttempts(_ index: DiskIndex, _ path: String) throws -> Int64? {
        try sqlInt(index, "SELECT attempts FROM denied_paths WHERE path=?", path)
    }

    private func retainedTimestamp(_ index: DiskIndex, _ path: String) throws -> Int64? {
        try sqlInt(index, "SELECT checked_ms FROM retained_paths WHERE path=?", path)
    }

    func testPartialAndFullRefreshCommitSiblingsAndRetainNestedBlockedSnapshot() throws {
        let (temp, root, index) = try fixture()
        defer {
            try? permissions(root.appendingPathComponent("branch/blocked").path, 0o700)
            try? permissions(root.appendingPathComponent("branch").path, 0o700)
            try? fm.removeItem(at: temp)
        }
        let branch = root.appendingPathComponent("branch")
        let blocked = branch.appendingPathComponent("blocked")
        let nested = blocked.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 8192).write(to: blocked.appendingPathComponent("old-file"))
        try Data(repeating: 5, count: 4096).write(to: nested.appendingPathComponent("old-child"))
        try index.refresh(root.path)
        let oldBlocked = try index.page(blocked.path)
        Thread.sleep(forTimeInterval:0.02)
        try index.refresh(nested.path)
        let oldNested = try index.page(nested.path)
        XCTAssertGreaterThan(try XCTUnwrap(oldNested.details.scanned),try XCTUnwrap(oldBlocked.details.scanned))
        let blockedScanned = try XCTUnwrap(oldBlocked.details.scanned)
        let nestedScanned = try XCTUnwrap(oldNested.details.scanned)

        try Data(repeating: 6, count: 2048).write(to: branch.appendingPathComponent("sibling-new"))
        Thread.sleep(forTimeInterval: 0.02)
        try permissions(blocked.path, 0o000)
        try index.refresh(branch.path)
        XCTAssertEqual(try index.page(branch.path).files, oldBlocked.files + 1,
                       "Readable siblings should commit with a blocked descendant")
        XCTAssertGreaterThan(try XCTUnwrap(index.page(branch.path).details.scanned),
                             try XCTUnwrap(oldBlocked.details.scanned),
                             "The successfully scanned sibling scope should have a later checked time")
        XCTAssertEqual(try index.page(blocked.path).details.scanned, blockedScanned,
                       "Retaining the old subtree must retain its checked time")
        XCTAssertEqual(try index.page(nested.path).details.scanned, nestedScanned,
                       "Nested retained folders must retain their checked time")
        let retainedMS = try XCTUnwrap(retainedTimestamp(index, blocked.path))
        let previousMS = Int64(blockedScanned.timeIntervalSince1970 * 1000)
        XCTAssertLessThanOrEqual(abs(retainedMS - previousMS), 1,
                                 "Retention metadata should use the previously checked time")
        XCTAssertEqual(try index.page(blocked.path).files, oldBlocked.files)
        XCTAssertEqual(try index.page(blocked.path).total, oldBlocked.total)
        XCTAssertEqual(try index.page(nested.path).files, oldNested.files)
        XCTAssertEqual(try index.page(nested.path).total, oldNested.total)
        XCTAssertEqual(try index.page(root.path).errors, 1)

        try Data(repeating: 7, count: 1024).write(to: root.appendingPathComponent("root-new"))
        try index.refresh(root.path)
        XCTAssertEqual(try index.page(root.path).files, oldBlocked.files + 2,
                       "A root rebuild should also retain the blocked branch")
        XCTAssertEqual(try index.page(blocked.path).total, oldBlocked.total)
        XCTAssertEqual(try index.page(nested.path).total, oldNested.total)
        XCTAssertEqual(try index.page(blocked.path).details.scanned, blockedScanned)
        XCTAssertEqual(try index.page(nested.path).details.scanned, nestedScanned)
        XCTAssertEqual(try retainedTimestamp(index, blocked.path), retainedMS)
    }

    func testRepeatedDenialProtectsAutomaticRefreshUntilExplicitRetry() throws {
        let (temp, root, index) = try fixture()
        defer {
            try? permissions(root.appendingPathComponent("branch/blocked").path, 0o700)
            try? fm.removeItem(at: temp)
        }
        let branch = root.appendingPathComponent("branch")
        let blocked = branch.appendingPathComponent("blocked")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        let payload = blocked.appendingPathComponent("payload")
        try Data(repeating: 1, count: 16384).write(to: payload)
        try index.refresh(root.path)
        let beforeBytes = try index.page(blocked.path).total
        let beforeScanned = try XCTUnwrap(index.page(blocked.path).details.scanned)

        try permissions(blocked.path, 0o000)
        try index.refresh(branch.path)
        XCTAssertEqual(try denialAttempts(index, blocked.path), 1)
        try index.refresh(branch.path)
        XCTAssertEqual(try denialAttempts(index, blocked.path), 2)
        let retainedMS = try XCTUnwrap(retainedTimestamp(index, blocked.path))
        let beforeMS = Int64(beforeScanned.timeIntervalSince1970 * 1000)
        XCTAssertLessThanOrEqual(abs(retainedMS - beforeMS), 1)

        try permissions(blocked.path, 0o700)
        try Data(repeating: 2, count: 65536).write(to: payload)
        try index.refresh(root.path, automatic: true)
        XCTAssertEqual(try index.page(blocked.path).total, beforeBytes,
                       "Automatic parent scans must leave a repeatedly denied subtree protected")
        XCTAssertEqual(try index.page(blocked.path).details.scanned, beforeScanned)
        XCTAssertEqual(try retainedTimestamp(index, blocked.path), retainedMS)

        try index.refresh(blocked.path, automatic: false)
        XCTAssertEqual(try index.page(blocked.path).total, try index.page(blocked.path + "/payload").total)
        XCTAssertGreaterThan(try index.page(blocked.path).total, beforeBytes)
        XCTAssertNil(try retainedTimestamp(index, blocked.path))
        XCTAssertNil(try denialAttempts(index, blocked.path))
    }

    func testSamePathDifferentDirectoryDoesNotInheritOldContents() throws {
        let (temp, root, index) = try fixture()
        let blocked = root.appendingPathComponent("blocked")
        defer {
            try? permissions(blocked.path, 0o700)
            try? fm.removeItem(at:temp)
        }
        try fm.createDirectory(at:blocked, withIntermediateDirectories:true)
        try Data([7]).write(to:blocked.appendingPathComponent("old"))
        try index.refresh(root.path)
        try fm.moveItem(at:blocked, to:temp.appendingPathComponent("moved"))
        try fm.createDirectory(at:blocked, withIntermediateDirectories:true)
        try permissions(blocked.path,0o000)
        try index.refresh(root.path)
        XCTAssertEqual(try index.page(root.path).files,0)
        XCTAssertNil(try index.page(blocked.path).details.scanned)
        XCTAssertNil(try retainedTimestamp(index,blocked.path))
        try index.refresh(root.path)
        XCTAssertNil(try retainedTimestamp(index,blocked.path))
        XCTAssertEqual(try denialAttempts(index,blocked.path),2)
    }

    func testUnreadableSelectedScopeThrowsWithoutReplacingItsSnapshot() throws {
        let (temp, root, index) = try fixture()
        defer {
            try? permissions(root.appendingPathComponent("selected").path, 0o700)
            try? fm.removeItem(at: temp)
        }
        let selected = root.appendingPathComponent("selected")
        try fm.createDirectory(at: selected, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 8192).write(to: selected.appendingPathComponent("saved"))
        try index.refresh(root.path)
        let before = try index.page(selected.path)
        let beforeCheck = try checked(index, selected.path)
        try permissions(selected.path, 0o000)
        XCTAssertThrowsError(try index.refresh(selected.path)) { XCTAssertTrue($0 is ReadFailure) }
        try permissions(selected.path, 0o700)
        let after = try index.page(selected.path)
        XCTAssertEqual(try denialAttempts(index, selected.path), 1)
        XCTAssertEqual(after.total, before.total)
        XCTAssertEqual(after.files, before.files)
        XCTAssertEqual(try checked(index, selected.path), beforeCheck)
    }

    func testCancellationDuringCommitRollsBackSnapshotAndRetentionRecords() throws {
        let (temp, root, index) = try fixture()
        defer {
            try? permissions(root.appendingPathComponent("blocked").path, 0o700)
            try? fm.removeItem(at: temp)
        }
        let blocked = root.appendingPathComponent("blocked")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        for i in 0..<500 { try Data(repeating: UInt8(i % 255), count: 32).write(to: root.appendingPathComponent("f\(i)")) }
        try Data(repeating: 9, count: 4096).write(to: blocked.appendingPathComponent("kept"))
        try index.refresh(root.path)
        let before = try index.page(root.path)
        try permissions(blocked.path, 0o000)
        var applying = false
        XCTAssertThrowsError(try index.refresh(root.path,
            progress: { if $0 == "변경 사항 적용 중" { applying = true } },
            cancelled: { applying })) { XCTAssertTrue($0 is CancellationError) }
        try permissions(blocked.path, 0o700)
        let after = try index.page(root.path)
        XCTAssertEqual(after.total, before.total)
        XCTAssertEqual(after.files, before.files)
        XCTAssertNil(try retainedTimestamp(index, blocked.path))
        XCTAssertNil(try denialAttempts(index, blocked.path))
    }

    func testHardLinkToVisibleSiblingDeduplicatesAfterContentUpdateWithScopedAndFullRetention() throws {
        let (temp, root, index) = try fixture()
        defer {
            try? permissions(root.appendingPathComponent("work/blocked").path, 0o700)
            try? fm.removeItem(at: temp)
        }
        let work = root.appendingPathComponent("work")
        let blocked = work.appendingPathComponent("blocked")
        let visible = work.appendingPathComponent("visible")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        let hiddenLink = blocked.appendingPathComponent("linked")
        try Data(repeating: 8, count: 65536).write(to: visible)
        try fm.linkItem(at: visible, to: hiddenLink)
        try index.refresh(root.path)
        let before = try index.page(root.path).total
        XCTAssertEqual(before, try index.page(visible.path).total)

        // Write through the visible name without replacing the inode, so the
        // protected alias remains a real hard link to the updated content.
        let handle = try FileHandle(forWritingTo: visible)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(repeating: 7, count: 196608))
        try handle.close()
        try permissions(blocked.path, 0o000)

        try index.refresh(work.path)
        var info = stat()
        XCTAssertEqual(lstat(visible.path, &info), 0)
        let updatedBytes = Int64(info.st_blocks) * 512
        XCTAssertGreaterThan(updatedBytes, before)
        XCTAssertEqual(try index.page(work.path).total, updatedBytes,
                       "Scoped retention must count the visible and retained aliases once")
        XCTAssertEqual(try index.page(visible.path).total, updatedBytes)
        XCTAssertEqual(try index.page(hiddenLink.path).total, updatedBytes)

        try index.refresh(root.path)
        XCTAssertEqual(try index.page(root.path).total, updatedBytes,
                       "A full refresh retaining the blocked alias must still count the inode once")
        XCTAssertEqual(try index.page(work.path).total, updatedBytes)
    }
}
