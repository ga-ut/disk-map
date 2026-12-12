import XCTest
@testable import DiskMap

@MainActor
final class ExplorerTests: XCTestCase {
    func testAsynchronousReloadKeepsLatestSelection() async throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults, watchChanges: false)
        explorer.start(fixture.root)
        let opened = await waitUntil { explorer.snapshot?.path == fixture.root.path }
        XCTAssertTrue(opened)

        let alpha = fixture.root.appendingPathComponent("alpha", isDirectory: true).path
        let beta = fixture.root.appendingPathComponent("beta", isDirectory: true).path
        let oldBetaID = try XCTUnwrap(explorer.snapshot?.entries.firstIndex { $0.path == beta })
        let oldPage = explorer.snapshot
        explorer.selected = oldBetaID
        explorer.show(fixture.root.path)
        let latestAlphaID = try XCTUnwrap(explorer.snapshot?.entries.firstIndex { $0.path == alpha })
        explorer.selected = latestAlphaID

        let reloaded = await waitUntil { explorer.snapshot !== oldPage && explorer.snapshot?.path == fixture.root.path && explorer.selectedPath == alpha }
        XCTAssertTrue(reloaded)
    }

    func testRapidNavigationsUseLastDestination() async throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults, watchChanges: false)
        explorer.start(fixture.root)
        let opened = await waitUntil { explorer.snapshot?.path == fixture.root.path }
        XCTAssertTrue(opened)

        let alpha = fixture.root.appendingPathComponent("alpha", isDirectory: true).path
        let beta = fixture.root.appendingPathComponent("beta", isDirectory: true).path
        explorer.show(alpha)
        explorer.show(beta)
        let navigated = await waitUntil { explorer.snapshot?.path == beta }
        XCTAssertTrue(navigated)
        XCTAssertFalse(explorer.failure != nil)
    }

    func testSamePathReplacementBuildsNewIndexAndReselectsRoot() async throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults, watchChanges: false)
        explorer.start(fixture.root)
        let opened = await waitUntil { explorer.snapshot?.path == fixture.root.path }
        XCTAssertTrue(opened)
        let oldURL = try XCTUnwrap(explorer.index?.url)

        let moved = fixture.base.appendingPathComponent("replaced-root")
        try FileManager.default.moveItem(at: fixture.root, to: moved)
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false)
        try Data(repeating: 7, count: 16384).write(to: fixture.root.appendingPathComponent("new-file"))
        explorer.start(fixture.root)

        let reselected = await waitUntil { explorer.scanning == nil && explorer.snapshot?.path == fixture.root.path }
        XCTAssertTrue(reselected)
        XCTAssertNotEqual(explorer.index?.url, oldURL)
        XCTAssertTrue(explorer.snapshot?.entries.contains { $0.name == "new-file" } == true)
    }

    func testVanishedDatabaseOffersAndCompletesRebuild() async throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults, watchChanges: false)
        explorer.start(fixture.root)
        let opened = await waitUntil { explorer.snapshot?.path == fixture.root.path }
        XCTAssertTrue(opened)
        let store = try XCTUnwrap(explorer.index)
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: store.url.path + suffix)
        }

        explorer.show(fixture.root.path)
        let rebuildOffered = await waitUntil { explorer.rebuild?.url == store.url }
        XCTAssertTrue(rebuildOffered)
        let storeToRebuild = try XCTUnwrap(explorer.rebuild)
        explorer.rebuildIndex(storeToRebuild)
        let recovered = await waitUntil { explorer.scanning == nil && explorer.snapshot?.path == fixture.root.path && explorer.rebuild == nil }
        XCTAssertTrue(recovered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url.path))
        XCTAssertTrue(explorer.snapshot?.entries.contains { $0.name == "alpha" } == true)
    }

    func testFolderChangesScopeAffectedChildrenAndOverflow() {
        var changes = FolderChanges()
        changes.add("/root/a/file", id: 10)
        changes.add("/root/a/other", id: 12)
        changes.add("/root/b/file", id: 11)
        XCTAssertEqual(changes.affectedChildren(of: "/root"), ["a", "b"])

        changes.acknowledge("/root/a", through: 10, full: false)
        XCTAssertNil(changes.pending["/root/a/file"])
        XCTAssertEqual(changes.pending["/root/a/other"], 12)
        XCTAssertEqual(changes.pending["/root/b/file"], 11)
        XCTAssertEqual(changes.affectedChildren(of: "/root"), ["a", "b"])
        changes.acknowledge("/root/b", through: 11, full: false)
        XCTAssertNil(changes.pending["/root/b/file"])
        XCTAssertEqual(changes.affectedChildren(of: "/root"), ["a"])

        var overflow = FolderChanges()
        for id in 1...2049 { overflow.add("/tree/item-\(id)", id: UInt64(id)) }
        XCTAssertEqual(overflow.pending.count, 2048)
        XCTAssertTrue(overflow.uncertain)
        overflow.acknowledge("/tree", through: 2047, full: true)
        XCTAssertTrue(overflow.uncertain, "A full scan before the lost event cannot clear uncertainty")
        overflow.acknowledge("/tree", through: 2049, full: true)
        XCTAssertFalse(overflow.uncertain)
        XCTAssertTrue(overflow.isEmpty)
    }

    func testExternalWriteIsFlaggedAndAcknowledgedOnlyOnRefresh() async throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults)
        explorer.start(fixture.root)
        let opened = await waitUntil { explorer.snapshot != nil && explorer.monitoring }
        XCTAssertTrue(opened)
        let original = try XCTUnwrap(explorer.snapshot)
        let target = fixture.root.appendingPathComponent("alpha/created")
        let process = try Process.run(URL(fileURLWithPath: "/usr/bin/touch"), arguments: [target.path])
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let detected = await waitUntil(timeout: 10) { explorer.changes.affectedChildren(of: original.path).contains("alpha") }
        XCTAssertTrue(detected)
        XCTAssertEqual(explorer.snapshot?.files, original.files)
        explorer.refreshItem(fixture.root.appendingPathComponent("alpha").path)
        let fresh = await waitUntil { explorer.snapshot?.files == original.files + 1 }
        XCTAssertTrue(fresh)
        XCTAssertFalse(explorer.changes.affectedChildren(of: original.path).contains("alpha"))
    }

    private func makeFixture() throws -> Fixture {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("ExplorerTests-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root", isDirectory: true)
        let cache = base.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("alpha", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("beta", isDirectory: true), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2048).write(to: root.appendingPathComponent("alpha/a"))
        try Data(repeating: 2, count: 4096).write(to: root.appendingPathComponent("beta/b"))
        let suiteName = "ExplorerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let index = try DiskIndex(root: root, directory: cache)
        try index.refresh(index.root)
        return Fixture(base: base, root: root, cache: cache, defaults: defaults, defaultsSuite: suiteName)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

private struct Fixture {
    let base: URL
    let root: URL
    let cache: URL
    let defaults: UserDefaults
    let defaultsSuite: String

    func clean() {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: base)
    }
}
