import Foundation
import XCTest
@testable import DiskMap

final class DuplicateFinderTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testFindsContentDuplicatesWithinScopeAndSkipsHardLinksAndSymlinks() throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let scope = base.appendingPathComponent("scope")
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        let payload = Data(repeating: 0x42, count: 8192)
        let independentPayload = Data(repeating: 0x17, count: 4097)
        let first = scope.appendingPathComponent("first.bin")
        try payload.write(to: first)
        try payload.write(to: scope.appendingPathComponent("nested-copy.bin"))
        try FileManager.default.createSymbolicLink(at: scope.appendingPathComponent("symlink.bin"), withDestinationURL: first)
        let hardlinkSource = scope.appendingPathComponent("hardlink-source.bin")
        try Data(repeating: 0x55, count: 513).write(to: hardlinkSource)
        try FileManager.default.linkItem(at: hardlinkSource, to: scope.appendingPathComponent("hardlink-alias.bin"))
        let linkedOnly = scope.appendingPathComponent("linked-only.bin")
        try independentPayload.write(to: linkedOnly)
        try FileManager.default.linkItem(at: linkedOnly, to: scope.appendingPathComponent("linked-only-alias.bin"))
        try Data([1, 2, 3]).write(to: base.appendingPathComponent("outside.bin"))
        let index = try DiskIndex(root: base, directory: base.appendingPathComponent("cache"))
        try index.refresh(index.root)

        let result = try DuplicateFinder.find(index: index, scope: scope.path, cancelled: { false }, progress: { _ in })
        XCTAssertEqual(result.groups.count, 1, "groups=\(result.groups.count), checked=\(result.filesChecked), skipped=\(result.skipped)")
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.size, Int64(payload.count))
        XCTAssertEqual(Set(group.files.map(\.path)), Set([first.path, scope.appendingPathComponent("nested-copy.bin").path]))
        XCTAssertGreaterThanOrEqual(result.skipped, 3)
    }

    func testComparesFinalChunkAndExcludesEmptyFiles() throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let scope = base.appendingPathComponent("scope")
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        var payload = Data(repeating: 0x42, count: 1_048_579)
        for name in ["a", "b"] {
            try payload.write(to: scope.appendingPathComponent(name))
            try Data().write(to: scope.appendingPathComponent(name + "-empty"))
        }
        payload[payload.count - 1] = 0x43
        try payload.write(to: scope.appendingPathComponent("c"))
        let index = try DiskIndex(root: base, directory: base.appendingPathComponent("cache"))
        try index.refresh(index.root)
        let result = try DuplicateFinder.find(index: index, scope: scope.path, cancelled: { false }, progress: { _ in })
        XCTAssertEqual(result.filesChecked, 3)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups.first?.files.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["a", "b"])
    }

    func testRejectsUnindexedOrOutOfRootScope() throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let indexed = base.appendingPathComponent("indexed"), unindexed = base.appendingPathComponent("unindexed")
        try FileManager.default.createDirectory(at: indexed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unindexed, withIntermediateDirectories: true)
        let index = try DiskIndex(root: base, directory: base.appendingPathComponent("cache"))
        try index.refresh(index.root)
        XCTAssertThrowsError(try DuplicateFinder.find(index: index, scope: unindexed.path + "/missing", cancelled: { false }, progress: { _ in }))
        XCTAssertThrowsError(try DuplicateFinder.find(index: index, scope: "/", cancelled: { false }, progress: { _ in }))
    }

    func testCancellationIsHonoredBeforeWalking() throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        try Data([1]).write(to: base.appendingPathComponent("one"))
        let index = try DiskIndex(root: base, directory: base.appendingPathComponent("cache"))
        try index.refresh(index.root)
        XCTAssertThrowsError(try DuplicateFinder.find(index: index, scope: index.root, cancelled: { true }, progress: { _ in })) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRejectsChangedScopeAndReplacedIndexedFile() throws {
        let base = try root(); defer { try? FileManager.default.removeItem(at: base) }
        let scope = base.appendingPathComponent("scope")
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        let old = scope.appendingPathComponent("same-name")
        try Data(repeating: 0x41, count: 2048).write(to: old)
        try Data(repeating: 0x41, count: 2048).write(to: scope.appendingPathComponent("duplicate"))
        let index = try DiskIndex(root: base, directory: base.appendingPathComponent("cache"))
        try index.refresh(index.root)

        try FileManager.default.removeItem(at: old)
        try Data(repeating: 0x42, count: 2048).write(to: old)
        let changedFileResult = try DuplicateFinder.find(index: index, scope: scope.path, cancelled: { false }, progress: { _ in })
        XCTAssertTrue(changedFileResult.groups.isEmpty)
        XCTAssertGreaterThanOrEqual(changedFileResult.skipped, 1)

        let moved = base.appendingPathComponent("moved-scope")
        try FileManager.default.moveItem(at: scope, to: moved)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        XCTAssertThrowsError(try DuplicateFinder.find(index: index, scope: scope.path, cancelled: { false }, progress: { _ in }))
    }
}
