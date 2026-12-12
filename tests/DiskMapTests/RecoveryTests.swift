import XCTest
@testable import DiskMap

final class RecoveryTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testPartialRefreshRequiresUsableIndexAndFullRefreshRecovers() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let cache = root.appendingPathComponent("cache")
        let index = try DiskIndex(root: root, directory: cache)
        XCTAssertThrowsError(try index.refresh(child.path)) { XCTAssertTrue($0 is IndexUnavailable) }
        try index.refresh(root.path)
        try FileManager.default.removeItem(at: index.url)
        XCTAssertThrowsError(try index.refresh(child.path)) { XCTAssertTrue($0 is IndexUnavailable) }
        try index.refresh(root.path)
        XCTAssertEqual(try index.page(root.path).folders, 2)
    }

    func testEmptyDatabasePartialRefreshIsUnavailableButRootRebuildWorks() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let index = try DiskIndex(root: root, directory: root.appendingPathComponent("cache"))
        try FileManager.default.createDirectory(at: index.directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: index.url.path, contents: Data()))
        XCTAssertThrowsError(try index.refresh(child.path)) { XCTAssertTrue($0 is IndexUnavailable) }
        try index.refresh(root.path)
        XCTAssertEqual(try index.page(root.path).folders, 2)
    }

    func testRefreshChecksRealParentAndRootIdentity() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent"), child = parent.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let index = try DiskIndex(root: root, directory: root.appendingPathComponent("cache"))
        try index.refresh(root.path)
        try FileManager.default.removeItem(at: parent)
        XCTAssertThrowsError(try index.refresh(child.path))

        let moved = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertThrowsError(try index.refresh(root.path))
    }

    func testUnreadableSelectedRootRollsBackButUnreadableDescendantCanCommit() throws {
        let root = try makeRoot(); defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path); try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: root.appendingPathComponent("root-file"))
        try Data(repeating: 2, count: 4096).write(to: child.appendingPathComponent("child-file"))
        let index = try DiskIndex(root: root, directory: root.appendingPathComponent("cache"))
        try index.refresh(root.path)
        let original = try index.page(root.path).total
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        XCTAssertThrowsError(try index.refresh(root.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        XCTAssertEqual(try index.page(root.path).total, original)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: child.path)
        try index.refresh(root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
        XCTAssertEqual(try index.page(root.path).errors, 1)
    }

    func testGrowingSurvivingHardLinkUpdatesOnlyRefreshedBranch() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let fileA = a.appendingPathComponent("shared"), fileB = b.appendingPathComponent("shared")
        try Data(repeating: 7, count: 65536).write(to: fileA)
        try FileManager.default.linkItem(at: fileA, to: fileB)
        let index = try DiskIndex(root: root, directory: root.appendingPathComponent("cache"))
        try index.refresh(root.path)
        try FileManager.default.removeItem(at: fileA)
        try Data(repeating: 8, count: 262144).write(to: fileB)
        try index.refresh(b.path)
        var info = stat(); XCTAssertEqual(lstat(fileB.path, &info), 0)
        let allocated = Int64(info.st_blocks) * 512
        XCTAssertEqual(try index.page(root.path).total, allocated)
        XCTAssertEqual(try index.page(b.path).total, allocated)
        XCTAssertEqual(try index.page(b.path).files, 1)
        XCTAssertEqual(try index.page(root.path).files, 1)
        XCTAssertEqual(try index.page(a.path).files, 0)
    }

    func testReplacingOnlyTopLevelBranchPreservesRootAndCounts() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let branch = root.appendingPathComponent("branch")
        try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
        for i in 0..<4096 { FileManager.default.createFile(atPath: branch.appendingPathComponent("f\(i)").path, contents: Data([1])) }
        let index = try DiskIndex(root: root, directory: root.appendingPathComponent("cache"))
        try index.refresh(root.path)
        XCTAssertEqual(try index.page(root.path).files, 4096)
        try FileManager.default.removeItem(at: branch)
        try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
        for i in 0..<3 { FileManager.default.createFile(atPath: branch.appendingPathComponent("n\(i)").path, contents: Data([2])) }
        try index.refresh(branch.path)
        XCTAssertEqual(try index.page(root.path).files, 3)
        XCTAssertEqual(try index.page(root.path).folders, 2)
    }
}
