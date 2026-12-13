import XCTest
import FSQScan
@testable import DiskMap

@MainActor
final class AutoRefreshTests: XCTestCase {
    func testAutomaticRefreshDefaultsOffAndPersistsOptIn() throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults, watchChanges: false)
        XCTAssertFalse(explorer.automaticRefreshEnabled)
        explorer.automaticRefreshEnabled = true
        XCTAssertTrue(fixture.defaults.bool(forKey: "automaticFolderRefreshEnabled"))
        explorer.automaticRefreshEnabled = false
        XCTAssertFalse(fixture.defaults.bool(forKey: "automaticFolderRefreshEnabled"))
    }

    func testQueueCoalescesChangesAndRejectsRootWideWork() throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let root = fixture.root.path
        var queue = AutoRefreshQueue()
        queue.add(root + "/alpha/one", root: root)
        queue.add(root + "/alpha", root: root)
        queue.add(root + "/beta", root: root)
        queue.add(root, root: root)
        XCTAssertEqual(queue.paths, [root + "/alpha", root + "/beta"])
        XCTAssertNotNil(queue.takeNext())
        XCTAssertEqual(queue.paths.count, 1)
    }

    func testSyntheticChangeAutomaticallyRefreshesOnlyChangedFolder() async throws {
        let fixture = try makeFixture()
        defer { fixture.clean() }
        let explorer = Explorer(directory: fixture.cache, defaults: fixture.defaults, watchChanges: false)
        explorer.start(fixture.root)
        let opened = await waitUntil { explorer.snapshot?.path == fixture.root.path }
        XCTAssertTrue(opened)
        explorer.automaticRefreshEnabled = true
        let extra = fixture.root.appendingPathComponent("alpha/new")
        try Data([9, 8, 7]).write(to: extra)
        explorer.enqueueAutomaticRefresh([extra.path])
        let refreshed = await waitUntil(timeout: 8) {
            explorer.scanning == nil && ((try? explorer.index?.page(fixture.root.appendingPathComponent("alpha").path).entries.contains { $0.name == "new" }) == true)
        }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(explorer.snapshot?.path, fixture.root.path)
    }

    func testAutomaticRefreshPausesForToolsAndDisablingCancelsQueuedWork() async throws {
        let f = try makeFixture()
        defer { f.clean() }
        let explorer = Explorer(directory:f.cache, defaults:f.defaults, watchChanges:false)
        explorer.start(f.root)
        let opened = await waitUntil { explorer.snapshot?.path == f.root.path }
        XCTAssertTrue(opened)
        let file = f.root.appendingPathComponent("root-item")
        try Data([9]).write(to:file)
        explorer.presentingTools = true
        explorer.automaticRefreshEnabled = true
        explorer.enqueueAutomaticRefresh([file.path])
        try await Task.sleep(nanoseconds:1_700_000_000)
        XCTAssertFalse(explorer.snapshot?.entries.contains { $0.name == "root-item" } == true)
        explorer.presentingTools = false
        explorer.automaticRefreshEnabled = false
        try await Task.sleep(nanoseconds:1_700_000_000)
        XCTAssertFalse(explorer.snapshot?.entries.contains { $0.name == "root-item" } == true)
        explorer.automaticRefreshEnabled = true
        explorer.enqueueAutomaticRefresh([file.path])
        let refreshed = await waitUntil { explorer.snapshot?.entries.contains { $0.name == "root-item" } == true }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(explorer.snapshot?.details.scope,file.path)
        explorer.automaticRefreshEnabled = false
    }

    func testAutomaticScopeLimitsAndBurstOverflow() throws {
        let f = try makeFixture()
        defer { f.clean() }
        let index = try DiskIndex(root:f.root,directory:f.cache)
        try index.refresh(index.root)
        let folder = index.root + "/alpha"
        XCTAssertNil(try AutoRefreshQueue.target(index.root,in:index))
        XCTAssertEqual(try AutoRefreshQueue.target(folder + "/old",in:index),folder)
        try Database(index.url,write:true).exec("UPDATE node SET files=50001 WHERE name='alpha'")
        XCTAssertNil(try AutoRefreshQueue.target(folder,in:index))
        XCTAssertEqual(try AutoRefreshQueue.target(folder + "/old",in:index),folder + "/old")
        var queue = AutoRefreshQueue()
        for n in 0...AutoRefreshQueue.limit { queue.add(folder + "/\(n)", root:index.root) }
        XCTAssertTrue(queue.overflowed)
        XCTAssertNil(queue.takeNext())
        queue.acknowledge(folder,pending:[:],full:false)
        queue.add(folder,root:index.root)
        XCTAssertEqual(queue.takeNext(),folder)
        XCTAssertTrue(scan([index.root], threads:2, entryLimit:1).exceededLimit)
        XCTAssertFalse(scan([index.root], threads:2, entryLimit:20).exceededLimit)
    }

    func testRepeatedDeniedAncestorSkipsAutomaticTargetButAllowsLegacySchema() throws {
        let f = try makeFixture()
        defer { f.clean() }
        let index = try DiskIndex(root:f.root,directory:f.cache)
        try index.refresh(index.root)
        let blocked = index.root + "/alpha"
        let db = try Database(index.url,write:true)
        try db.exec("CREATE TABLE IF NOT EXISTS denied_paths(path TEXT PRIMARY KEY, attempts INTEGER)")
        let q = try Statement(db,"INSERT INTO denied_paths VALUES(?,2)")
        try q.bind(1,blocked); try q.run()
        XCTAssertNil(try AutoRefreshQueue.target(blocked + "/old",in:index))
        try db.exec("DROP TABLE denied_paths")
        XCTAssertEqual(try AutoRefreshQueue.target(blocked + "/old",in:index),blocked)
    }

    func testScannerUsesBlockedDirectoryCodeWithoutOpeningIt() throws {
        let f = try makeFixture()
        defer { f.clean() }
        let blocked = f.root.appendingPathComponent("alpha").path
        let result = scan([f.root.path],threads:2,blockedDirectories:[blocked:EACCES])
        XCTAssertTrue(result.unreadableDirectories.contains(blocked))
        XCTAssertTrue(result.issues.contains(ScanIssue(path:blocked,code:EACCES)))
        XCTAssertFalse(result.entries.contains { result.path($0).hasPrefix(blocked + "/") })
    }

    private func makeFixture() throws -> Fixture {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("AutoRefreshTests-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root", isDirectory: true)
        let cache = base.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("alpha", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("beta", isDirectory: true), withIntermediateDirectories: true)
        try Data([1]).write(to: root.appendingPathComponent("alpha/old"))
        let suite = "AutoRefreshTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return Fixture(base: base, root: root, cache: cache, defaults: defaults, suite: suite)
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
    let suite: String
    func clean() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }
}
