import Foundation
import FSQScan
import XCTest
@testable import DiskMap

final class CleanupCatalogReuseTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var root: URL!
    private var store: DiskIndex!

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        root = temp.appendingPathComponent("fixture")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        store = try DiskIndex(root:root,directory:temp.appendingPathComponent("cache"))
    }

    override func tearDownWithError() throws { try fm.removeItem(at:temp) }

    private func write(_ relative: String, size: Int = 8192) throws {
        let file = root.appendingPathComponent(relative)
        try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(repeating:5,count:size).write(to:file)
    }

    func testRemovalIsIdempotentAndChangesOnlyTheMatchingBranch() {
        func item(_ path: String, _ bytes: Int64, inode: Int64 = 10) -> CleanupItem {
            let entry = MapEntry(name:baseName(path),path:path,kind:kindDir,bytes:bytes,device:1,inode:inode)
            return CleanupItem(entry:entry,category:.swift,project:parentDir(path),files:1)
        }
        func project(_ path: String, _ bytes: Int64) -> CleanupProject {
            CleanupProject(path:path,linked:false,bytes:bytes,activity:nil,repository:path + "/.git")
        }
        let target = item("/repo/nested/.build",80)
        let sibling = item("/repo/nested/.build-copy/.build",12)
        let catalog = CleanupCatalog(items:[target,item(target.id + "/sub/.build",20),sibling],
            projects:[project("/repo",150),project("/repo/nested",100),project("/repo2",95),
                      project(target.id + "/sub",25)],
            truncated:true,updated:.distantPast)
        let date = Date()
        let kept = catalog.removing(item(target.id,80,inode:11))
        XCTAssertEqual(kept.items.count,3)
        let result = catalog.removing(target,updated:date)
        XCTAssertEqual(result.items.map(\.id),[sibling.id])
        XCTAssertEqual(result.groups.first?.bytes,12)
        XCTAssertEqual(result.projects.map(\.path),["/repo2","/repo","/repo/nested"])
        XCTAssertEqual(result.projects.map(\.bytes),[95,70,20])
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.updated,date)
        XCTAssertEqual(result.removing(target).projects.map(\.bytes),[95,70,20])
        XCTAssertEqual(result.removing(target).updated,date)
    }

    func testSmallScopeIncludesSelfAndNearestProjectOutsideScope() throws {
        try write("repo/.git/HEAD")
        try write("repo/sources/.build/object")
        try write("repo/sources/nested/.git/HEAD")
        try write("repo/sources/nested/target/file")
        // Make the selected scope small enough to use parent/name lookups.
        for offset in 0..<100 { try write("other/target/file-\(offset)") }
        try store.refresh(store.root)
        let path = store.root + "/repo/sources"
        let scoped = try CleanupCatalog.load(store,scope:path)
        XCTAssertEqual(scoped.items.count,2)
        XCTAssertEqual(scoped.items.first { $0.category == .swift }?.project,store.root + "/repo")
        XCTAssertEqual(scoped.items.first { $0.category == .rust }?.project,path + "/nested")
        XCTAssertEqual(scoped.projects.map(\.path),[path + "/nested"])
        let selfOnly = try CleanupCatalog.load(store,scope:path + "/.build")
        XCTAssertEqual(selfOnly.items.map(\.id),[path + "/.build"])
        XCTAssertEqual(selfOnly.items.first?.project,store.root + "/repo")
        XCTAssertTrue(selfOnly.projects.isEmpty)
    }

    func testSingleRefreshReplacesIdentityAndMatchesReclassifiedProjectTotals() throws {
        try write("repo/.git/HEAD")
        try write("repo/nested/.git/HEAD")
        try write("repo/nested/.build/old")
        try write("other/.git/HEAD")
        try write("other/target/large",size:32_768)
        try store.refresh(store.root)
        let catalog = try CleanupCatalog.load(store,scope:store.root)
        let item = try XCTUnwrap(catalog.items.first { $0.category == .swift })
        XCTAssertNil(try catalog.refreshing(item,in:store))
        try fm.moveItem(at:URL(fileURLWithPath:item.id),to:temp.appendingPathComponent("previous"))
        try write("repo/nested/.build/larger",size:65_536)
        try write("repo/nested/.build/extra")
        try store.refresh(item.id)
        let result = try XCTUnwrap(catalog.refreshing(item,in:store))
        let reloaded = try CleanupCatalog.load(store,scope:store.root)
        let refreshed = try XCTUnwrap(result.items.first)
        XCTAssertEqual(refreshed.id,item.id)
        XCTAssertNotEqual(refreshed.entry.inode,item.entry.inode)
        XCTAssertEqual(refreshed.entry.inode,reloaded.items.first?.entry.inode)
        XCTAssertEqual(refreshed.files,2)
        XCTAssertEqual(result.items.map(\.bytes),reloaded.items.map(\.bytes))
        XCTAssertEqual(result.projects.map(\.path),reloaded.projects.map(\.path))
        XCTAssertEqual(result.projects.map(\.bytes),reloaded.projects.map(\.bytes))
        XCTAssertEqual(result.updated,reloaded.updated)
        XCTAssertEqual(result.removing(item).items.count,2)
    }

    func testRefreshFallsBackForNewMarkersAndVanishedItems() throws {
        try write("repo/.git/HEAD")
        try write("repo/sub/.build/old")
        try store.refresh(store.root)
        let catalog = try CleanupCatalog.load(store,scope:store.root)
        let item = try XCTUnwrap(catalog.items.first)
        try write("repo/sub/.git/HEAD")
        try store.refresh(item.id)
        XCTAssertNil(try catalog.refreshing(item,in:store))
        try fm.moveItem(at:root.appendingPathComponent("repo/sub/.git"),to:temp.appendingPathComponent("marker"))
        try write("repo/sub/.build/.git/HEAD")
        try store.refresh(item.id)
        XCTAssertNil(try catalog.refreshing(item,in:store))
        try fm.moveItem(at:URL(fileURLWithPath:item.id),to:temp.appendingPathComponent("previous"))
        try store.refresh(item.id)
        XCTAssertNil(try catalog.refreshing(item,in:store))
    }
}
