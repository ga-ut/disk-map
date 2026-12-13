import XCTest
import FSQScan
@testable import DiskMap

final class CleanupTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var root: URL!
    private var store: DiskIndex!
    private var old: Date { Date(timeIntervalSinceNow: -4 * 86_400) }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        root = base.appendingPathComponent("샘플")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        store = try DiskIndex(root:root,directory:base.appendingPathComponent("cache"))
    }
    override func tearDownWithError() throws { try fm.removeItem(at:base) }

    @discardableResult
    private func write(_ path:String, _ value:String = "fixture") throws -> URL {
        let target = root.appendingPathComponent(path)
        try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(value.utf8).write(to:target)
        return target
    }
    private func idle() throws -> CleanupProbe {
        try CleanupProbe(lsofOutput:Data("p1\0\nfcwd\0n/unrelated\0\n".utf8))
    }
    private func staleBuild() throws -> CleanupItem {
        let git = try CleanupCommand.run("/usr/bin/git", ["-C",root.path,"init","-q"])
        XCTAssertEqual(git.status,0)
        try write("Package.swift")
        try write(".gitignore",".build/\n")
        let binary = try write(".build/item.o")
        for path in [binary, binary.deletingLastPathComponent()] {
            try fm.setAttributes([.modificationDate:old],ofItemAtPath:path.path)
        }
        try store.refresh(store.root)
        return try XCTUnwrap(CleanupCatalog.load(store,scope:store.root).items.first)
    }

    func testIndexedScopeNestedDependenciesAndSharedWorktreeIdentity() throws {
        try write("repo/.git/HEAD")
        try write("repo/node_modules/child/node_modules/extra")
        try write("repo/node_modules/child/build/out")
        try write("copy/.git","gitdir: \(root.path)/repo/.git/worktrees/copy\n")
        try write("copy/node_modules/data")
        try write("outside/target/product")
        try store.refresh(store.root)
        let catalog = try CleanupCatalog.load(store,scope:store.root)
        XCTAssertEqual(catalog.projects.count,2)
        XCTAssertEqual(Set(catalog.projects.map(\.repository)).count,1)
        XCTAssertEqual(catalog.projects.filter(\.linked).count,1)
        XCTAssertEqual(catalog.items.count,3)
        XCTAssertEqual(catalog.items.filter { $0.category == .packages }.count,2)
        let repo = try CleanupCatalog.load(store,scope:store.root + "/repo")
        XCTAssertEqual(repo.items.count,1)
        XCTAssertEqual(repo.items.first?.files,2)
        XCTAssertEqual(repo.items.first?.project,store.root + "/repo")
        XCTAssertThrowsError(try CleanupCatalog.load(store,scope:store.root,cancelled:{true}))
        XCTAssertThrowsError(try CleanupCatalog.load(store,scope:"/"))
    }

    func testGitSubmoduleIsNotALinkedWorktree() throws {
        try write("repo/.git/HEAD")
        try write("repo/sub/.git","gitdir: ../.git/modules/sub\n")
        try write("other/.git","gitdir: ../repo/.git/worktrees/other\n")
        try store.refresh(store.root)
        let projects = try CleanupCatalog.load(store,scope:store.root).projects
        XCTAssertEqual(projects.count,3)
        XCTAssertEqual(projects.filter(\.linked).map(\.path),[store.root + "/other"])
        XCTAssertEqual(Set(projects.map(\.repository)).count,2)
    }

    func testNewestObservedNestedProjectActivityAndLegacyFallback() throws {
        try write("demo/.git/HEAD")
        let file = try write("demo/src/deep/data")
        try fm.setAttributes([.modificationDate:Date(timeIntervalSinceNow:7200)],ofItemAtPath:file.path)
        try store.refresh(store.root)
        func stamp() throws -> Date { try XCTUnwrap(CleanupCatalog.load(store,scope:store.root).projects.first?.activity) }
        let first = try stamp()
        XCTAssertGreaterThan(first.timeIntervalSinceNow,7100)
        try fm.setAttributes([.modificationDate:Date(timeIntervalSinceNow:10800)],ofItemAtPath:file.path)
        try store.refresh(file.path)
        XCTAssertGreaterThan(try stamp(),first)
        try Database(store.url,write:true).exec("DROP TABLE project_activity")
        XCTAssertLessThan(try stamp(),first)
    }

    func testSmartMoveFailsClosedAfterNestedChange() throws {
        let item = try staleBuild()
        let review = try CleanupReview.inspect(item,store:store,probe:idle())
        XCTAssertEqual(review.assessment.risk,.candidate,review.assessment.reason)
        let permit = try XCTUnwrap(review.permit)
        let request = try TrashRequest(store:store,entry:item.entry,permit:permit)
        try write(".build/item.o","changed")
        var moved = false
        XCTAssertThrowsError(try request.perform { _ in moved = true })
        XCTAssertFalse(moved)
        XCTAssertTrue(fm.fileExists(atPath:item.id))
        XCTAssertEqual(try CleanupReview.inspect(item,store:store,probe:idle()).assessment.risk,.review)
    }

    func testNestedRepositoryAndMissingIdentityStayOutOfCandidates() throws {
        let item = try staleBuild()
        try write(".build/.git/HEAD")
        for path in [".build/.git/HEAD",".build/.git",".build"] {
            try fm.setAttributes([.modificationDate:old],ofItemAtPath:root.appendingPathComponent(path).path)
        }
        try store.refresh(store.root)
        let refreshed = try XCTUnwrap(CleanupCatalog.load(store,scope:store.root).items.first)
        XCTAssertEqual(try CleanupReview.inspect(refreshed,store:store,probe:idle()).assessment.risk,.protected)
        try Database(store.url,write:true).exec("UPDATE node SET ino=0 WHERE name='.build'")
        let legacy = try XCTUnwrap(CleanupCatalog.load(store,scope:store.root).items.first)
        XCTAssertEqual(item.id,legacy.id)
        XCTAssertNil(try CleanupReview.inspect(legacy,store:store,probe:idle()).permit)
    }

    func testDeviceSDKVMAndTemporaryClassification() {
        let kinds: [(String,CleanupKind)] = [
            ("/CoreSimulator/Devices/" + UUID().uuidString,.simulator),
            ("/Developer/SDKs/MacOSX27.0.sdk",.sdk),("/home/.android/avd",.android),
            ("/home/Library/Caches/Google/AndroidStudio2026.1",.android),
            ("/home/.colima",.docker),("/home/Library/Containers/com.docker.docker",.docker),
            ("/home/Library/Caches/ms-playwright",.browser),("/project/.gradle",.gradle)
        ]
        for (path,kind) in kinds { XCTAssertEqual(CleanupCatalog.category(path,folder:true,bytes:100),kind) }
        XCTAssertEqual(CleanupCatalog.category("/private/tmp/movie.mp4.sb-test",folder:false,bytes:15_000_000),.recording)
        XCTAssertNil(CleanupCatalog.category("/Users/test/home.mov",folder:false,bytes:50_000_000))
        let sim = SimulatorState(name:"A",state:"Booted",dataPath:"/example",isAvailable:true,lastBootedAt:nil)
        XCTAssertEqual(sim.assessment.risk,.busy)
    }

    func testLowSpaceCrossingAndRecovery() {
        var gate = LowSpaceGate()
        XCTAssertFalse(gate.check(free:101,threshold:100))
        XCTAssertTrue(gate.check(free:99,threshold:100))
        XCTAssertFalse(gate.check(free:98,threshold:100))
        XCTAssertFalse(gate.check(free:105,threshold:100))
        XCTAssertFalse(gate.check(free:97,threshold:100))
        XCTAssertFalse(gate.check(free:120,threshold:100))
        XCTAssertTrue(gate.check(free:90,threshold:100))
        XCTAssertFalse(gate.check(free:93,threshold:90))
        XCTAssertFalse(gate.low)
        XCTAssertTrue(gate.check(free:93,threshold:100))
        XCTAssertFalse(gate.check(free:93,threshold:110))
        XCTAssertNotNil(DiskSpace.sample("/"))
        let receipt = SpaceReceipt(folder:"/",bytes:1024,before:.init(total:1000,free:100),after:.init(total:1000,free:80))
        XCTAssertEqual(receipt.delta,-20)
    }

    func testTrashMeasurementSkipsHardLinksAndDoesNotFollowSymlinks() throws {
        let file = try write("example")
        let allocated = try DiskSpace.trashSize(at:root)
        XCTAssertGreaterThan(allocated,0)
        try fm.linkItem(at:file,to:root.appendingPathComponent("second"))
        XCTAssertEqual(try DiskSpace.trashSize(at:root),allocated)
        try fm.createSymbolicLink(at:base.appendingPathComponent("alias"),withDestinationURL:root)
        XCTAssertThrowsError(try DiskSpace.trashSize(at:base.appendingPathComponent("alias")))
        XCTAssertTrue(fm.fileExists(atPath:file.path))
    }
}
