import XCTest
@testable import DiskMap

@MainActor
final class OnboardingTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let cache: URL
        let defaults: UserDefaults
        var child: URL { root.appendingPathComponent("project") }
        @MainActor func explorer() -> Explorer {
            Explorer(directory: cache, defaults: defaults, watchChanges: false)
        }
    }

    private func fixture() throws -> Fixture {
        let id = "Onboarding-\(UUID().uuidString)"
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(id).resolvingSymlinksInPath()
        let fixture = Fixture(root: base.appendingPathComponent("root"),
                              cache: base.appendingPathComponent("cache"),
                              defaults: try XCTUnwrap(UserDefaults(suiteName: id)))
        try FileManager.default.createDirectory(at: fixture.child, withIntermediateDirectories: true)
        addTeardownBlock {
            fixture.defaults.removePersistentDomain(forName: id)
            try FileManager.default.removeItem(at: base)
        }
        try Data([42]).write(to: fixture.child.appendingPathComponent("keep"))
        return fixture
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() {
            if ProcessInfo.processInfo.systemUptime >= deadline { throw IndexError("Onboarding timed out") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testFirstCleanupOpensOnlyAfterMapAndDoesNotReopenOnRelaunch() async throws {
        let f = try fixture()
        let explorer = f.explorer()
        explorer.launch(arguments: [])
        XCTAssertNil(explorer.snapshot)
        XCTAssertNil(explorer.scanning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.cache.path))
        explorer.startCleanup(f.root)
        XCTAssertTrue(explorer.preparingCleanup)
        XCTAssertFalse(explorer.showingCleanup)
        try await wait { explorer.showingCleanup }
        XCTAssertTrue(explorer.guidedCleanup)
        XCTAssertEqual(explorer.snapshot?.path, f.root.path)
        XCTAssertFalse(explorer.busy)
        XCTAssertNil(explorer.trashRequest)
        XCTAssertEqual(try Data(contentsOf: f.child.appendingPathComponent("keep")), Data([42]))
        explorer.showingCleanup = false
        XCTAssertFalse(explorer.guidedCleanup)
        let restored = f.explorer()
        restored.launch(arguments: [])
        try await wait { restored.snapshot?.path == f.root.path }
        XCTAssertFalse(restored.preparingCleanup)
        XCTAssertFalse(restored.showingCleanup)
    }

    func testCleanupCanReuseAnActiveParentMapForOnlyTheRequestedFolder() async throws {
        let f = try fixture()
        let explorer = f.explorer()
        explorer.start(f.root)
        try await wait { explorer.snapshot != nil }
        XCTAssertFalse(explorer.showingCleanup)
        let original = try XCTUnwrap(explorer.index)
        let first = try XCTUnwrap(explorer.snapshot?.lastIndexUpdate)
        explorer.startCleanup(f.child)
        XCTAssertTrue(explorer.preparingCleanup)
        XCTAssertNil(explorer.scanning)
        try await wait { explorer.showingCleanup }
        XCTAssertEqual(explorer.snapshot?.path, f.child.path)
        XCTAssertEqual(explorer.snapshot?.lastIndexUpdate, first)
        XCTAssertEqual(explorer.index?.url, original.url)
        XCTAssertEqual(try IndexLibrary.load(directory: f.cache, active: original).count, 1)
        explorer.showingCleanup = false
        explorer.back()
        try await wait { explorer.snapshot?.path == f.root.path }
        XCTAssertFalse(explorer.showingCleanup)
    }

    func testCancelledOrSupersededCleanupNeverPresentsOnAnotherMap() async throws {
        let f = try fixture()
        let explorer = f.explorer()
        explorer.startCleanup(f.root)
        explorer.cancel()
        XCTAssertFalse(explorer.preparingCleanup)
        XCTAssertFalse(explorer.showingCleanup)
        explorer.start(f.root)
        try await wait { explorer.snapshot != nil }
        XCTAssertFalse(explorer.showingCleanup)
        explorer.startCleanup(f.child)
        explorer.cancel()
        XCTAssertFalse(explorer.busy)
        explorer.startCleanup(f.child)
        let prior = explorer.snapshot
        explorer.show(f.root.path)
        try await wait { explorer.snapshot !== prior }
        XCTAssertEqual(explorer.snapshot?.path, f.root.path)
        XCTAssertFalse(explorer.preparingCleanup)
        XCTAssertFalse(explorer.showingCleanup)
    }

    func testInvalidOrExcludedFolderDoesNotLeakCleanupIntent() async throws {
        let f = try fixture()
        let explorer = f.explorer()
        explorer.startCleanup(f.root.appendingPathComponent("missing"))
        XCTAssertNotNil(explorer.failure)
        XCTAssertFalse(explorer.preparingCleanup)
        try FileManager.default.createDirectory(at: f.cache, withIntermediateDirectories: true)
        explorer.startCleanup(f.cache)
        try await wait { explorer.failure != nil && !explorer.busy }
        XCTAssertFalse(explorer.showingCleanup)
        explorer.start(f.child)
        try await wait { explorer.snapshot != nil }
        XCTAssertFalse(explorer.preparingCleanup)
        XCTAssertFalse(explorer.showingCleanup)
    }
}
