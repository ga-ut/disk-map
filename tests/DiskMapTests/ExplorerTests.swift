import XCTest
import Combine
@testable import DiskMap

@MainActor
final class ExplorerTests: XCTestCase {
    func testRepeatedWritesAdvanceWatermarksWithoutRedrawingTheMap() async throws {
        let f = try makeFixture()
        defer { f.clean() }
        let ex = Explorer(directory:f.cache,defaults:f.defaults,watchChanges:false)
        ex.start(f.root)
        try await expect { ex.snapshot?.path == f.root.path && !ex.busy }
        let index = try XCTUnwrap(ex.index)
        let path = index.root + "/a"
        var publications = 0
        let watch = ex.objectWillChange.sink { publications += 1 }
        defer { watch.cancel() }
        for id in 1...100 { ex.receiveChanges([(path,UInt64(id))],lost:nil,for:index) }
        XCTAssertEqual(ex.changes.pending[path],100)
        XCTAssertEqual(publications,1)
        ex.receiveChanges([],lost:101,for:index)
        XCTAssertTrue(ex.changes.uncertain)
        let firstGap = publications
        for id in 102...200 { ex.receiveChanges([(path,UInt64(id))],lost:UInt64(id),for:index) }
        XCTAssertEqual(publications,firstGap)
        var state = ex.changes
        state.acknowledge(index.root,through:199,full:true)
        XCTAssertTrue(state.uncertain)
        XCTAssertEqual(state.pending[path],200)
    }

    func testSearchIsLiteralUnicodeBoundedAndOnlyUsesIndex() throws {
        let f = try makeFixture()
        defer { f.clean() }
        let file = f.root.appendingPathComponent("alpha/한글%_!Report.TXT")
        try Data([1,2]).write(to: file)
        let store = try DiskIndex(root: f.root, directory: f.cache)
        try store.refresh(store.root)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try store.search("한글%_!report.txt").map(\.path), [file.path])
        XCTAssertEqual(try store.search("%").count, 1)
        XCTAssertEqual(try store.search("_").count, 1)
        XCTAssertEqual(try store.search("a", limit: 1).count, 1)
        XCTAssertTrue(try store.search("").isEmpty)
        XCTAssertThrowsError(try store.search("AB", cancelled: { true }))
        try store.refresh(f.root.appendingPathComponent("alpha").path)
        XCTAssertTrue(try store.search("report").isEmpty)
    }

    func testHistoryRestoresSelectionBranchesAndResetsPerMap() async throws {
        let f = try makeFixture()
        defer { f.clean() }
        let ex = Explorer(directory: f.cache, defaults: f.defaults, watchChanges: false)
        let root = f.root.path, alpha = root + "/alpha", beta = root + "/beta"
        ex.start(f.root)
        try await expect { ex.snapshot?.path == root }
        ex.selected = try XCTUnwrap(ex.snapshot?.entries.firstIndex { $0.path == alpha })
        ex.locate(beta + "/b")
        try await expect { ex.selectedPath == beta + "/b" }
        XCTAssertTrue(ex.canGoBack)
        ex.back()
        try await expect { ex.snapshot?.path == root && ex.selectedPath == alpha }
        XCTAssertTrue(ex.canGoForward)
        ex.forward()
        try await expect { ex.selectedPath == beta + "/b" }
        ex.back()
        try await expect { ex.snapshot?.path == root }
        ex.show(alpha)
        try await expect { ex.snapshot?.path == alpha }
        XCTAssertFalse(ex.canGoForward)
        let previous = ex.snapshot
        ex.refreshItem(alpha)
        try await expect { ex.scanning == nil && ex.snapshot !== previous }
        ex.back()
        try await expect { ex.snapshot?.path == root }
        XCTAssertFalse(ex.canGoBack)
        ex.start(URL(fileURLWithPath: beta), independent: true)
        try await expect { ex.index?.root == beta && ex.snapshot?.path == beta }
        XCTAssertFalse(ex.canGoBack)
        XCTAssertFalse(ex.canGoForward)
    }

    private func expect(_ condition: () -> Bool) async throws {
        let ok = await waitUntil(condition)
        XCTAssertTrue(ok)
        if !ok { throw IndexUnavailable() }
    }

    func testTrashRequiresIdentityAndNeverFallsBackToRemoval() throws {
        let f = try makeFixture()
        defer { f.clean() }
        let index = try DiskIndex(root: f.root, directory: f.cache)
        let page = try index.page(index.root)
        let folder = try XCTUnwrap(page.entries.first { $0.name == "alpha" })
        let file = try XCTUnwrap(page.entries.first { $0.name == "a" })
        let pending = try TrashRequest(store: index, entry: file)
        XCTAssertThrowsError(try pending.perform { _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        var seen: URL?
        try pending.perform { seen = $0 }
        XCTAssertEqual(seen?.path, file.path)
        let dirRequest = try TrashRequest(store: index, entry: folder)
        let saved = f.root.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: URL(fileURLWithPath: folder.path), to: saved)
        try FileManager.default.createSymbolicLink(atPath: folder.path, withDestinationPath: saved.path)
        XCTAssertThrowsError(try pending.perform { _ in XCTFail("Followed a link") })
        XCTAssertThrowsError(try dirRequest.perform { _ in XCTFail("Moved a replaced directory") })
        XCTAssertThrowsError(try TrashRequest(store: index, entry: file))
    }

    func testReplacedFileIsNotTrashedAndOldFolderNeedsRefresh() throws {
        let f = try makeFixture()
        defer { f.clean() }
        let store = try DiskIndex(root: f.root, directory: f.cache)
        let alpha = store.root + "/alpha"
        let db = try Database(store.url, write: true)
        try db.exec("UPDATE node SET dev=0,ino=0 WHERE name='alpha'")
        let page = try store.page(store.root)
        let old = try XCTUnwrap(page.entries.first { $0.path == alpha })
        XCTAssertThrowsError(try TrashRequest(store: store, entry: old))
        try store.refresh(alpha)
        let updated = try store.page(store.root)
        let directory = try XCTUnwrap(updated.entries.first { $0.path == alpha })
        _ = try TrashRequest(store: store, entry: directory)
        let file = try XCTUnwrap(updated.entries.first { $0.name == "a" })
        let request = try TrashRequest(store: store, entry: file)
        try Data([42]).write(to: URL(fileURLWithPath: file.path), options: .atomic)
        XCTAssertThrowsError(try request.perform { _ in XCTFail("Moved a replacement file") })
        XCTAssertThrowsError(try TrashRequest(store: store, entry: file))
    }

    func testPreviewAndCancelNeverChangeFile() async throws {
        let f = try makeFixture()
        defer { f.clean() }
        let ex = Explorer(directory: f.cache, defaults: f.defaults, watchChanges: false)
        ex.start(f.root)
        try await expect { ex.snapshot != nil }
        let file = try XCTUnwrap(ex.snapshot?.entries.first { $0.name == "a" })
        ex.preview(file)
        XCTAssertEqual(ex.previewURL?.path, file.path)
        ex.preview(file)
        XCTAssertNil(ex.previewURL)
        ex.requestTrash(file)
        XCTAssertNotNil(ex.trashRequest)
        ex.trashRequest = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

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
