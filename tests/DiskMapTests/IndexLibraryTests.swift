import XCTest
@testable import DiskMap

final class IndexLibraryTests: XCTestCase {
    func testListsSizeDatePathAndLegacyFallback() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = base.appendingPathComponent("cache")
        let rootA = base.appendingPathComponent("A"), rootB = base.appendingPathComponent("B")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootA, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let active = try DiskIndex(root: rootA, directory: cache)
        let legacy = try DiskIndex(root: rootB, directory: cache)
        try active.refresh(active.root)
        try legacy.refresh(legacy.root)
        do {
            let db = try Database(active.url, write: true)
            try db.exec("DROP TABLE IF EXISTS map_info")
        }
        do {
            let db = try Database(legacy.url, write: true)
            try db.exec("DROP TABLE IF EXISTS map_info")
            try db.exec("CREATE TABLE map_info(path TEXT); INSERT INTO map_info VALUES('/saved/legacy');")
        }
        let rows = try IndexLibrary.load(directory: cache, active: active)
        XCTAssertEqual(rows.count, 2)
        let activeRow = try XCTUnwrap(rows.first { $0.isActive })
        XCTAssertEqual(activeRow.path, active.root)
        XCTAssertNotNil(activeRow.updated)
        let legacyRow = try XCTUnwrap(rows.first { !$0.isActive })
        XCTAssertEqual(legacyRow.path, "/saved/legacy")
        XCTAssertGreaterThan(legacyRow.bytes, 0)
        XCTAssertNotNil(legacyRow.updated)
    }

    func testDeletesOnlyInactiveIndexFilesAndRejectsSymlink() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = base.appendingPathComponent("cache")
        let rootA = base.appendingPathComponent("A"), rootB = base.appendingPathComponent("B")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootA, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let active = try DiskIndex(root: rootA, directory: cache)
        let inactive = try DiskIndex(root: rootB, directory: cache)
        try active.refresh(active.root)
        try inactive.refresh(inactive.root)
        let item = try XCTUnwrap(IndexLibrary.load(directory: cache, active: active).first { !$0.isActive })
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: inactive.url.path + "-shm"))

        XCTAssertThrowsError(try IndexLibrary.remove(IndexLibrary.load(directory: cache, active: active).first { $0.isActive }!, directory: cache, active: active, busy: false))
        XCTAssertThrowsError(try IndexLibrary.remove(item, directory: cache, active: active, busy: true))
        try IndexLibrary.remove(item, directory: cache, active: active, busy: false)
        XCTAssertFalse(fm.fileExists(atPath: inactive.url.path))
        XCTAssertFalse(fm.fileExists(atPath: inactive.url.path + "-shm"))
        XCTAssertTrue(fm.fileExists(atPath: active.url.path))

        let outside = base.appendingPathComponent("outside")
        try Data([9]).write(to: outside)
        let linked = cache.appendingPathComponent(String(repeating: "a", count: 64) + ".sqlite")
        try fm.createSymbolicLink(at: linked, withDestinationURL: outside)
        XCTAssertTrue(try IndexLibrary.load(directory: cache, active: active).allSatisfy { $0.url != linked })
        let crafted = IndexLibraryItem(id: String(repeating: "a", count: 64), url: linked, path: nil, updated: nil, bytes: 0, isActive: false)
        XCTAssertThrowsError(try IndexLibrary.remove(crafted, directory: cache, active: active, busy: false))
        XCTAssertEqual(try Data(contentsOf: outside), Data([9]))
    }
}
