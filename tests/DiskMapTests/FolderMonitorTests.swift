import CoreServices
import FSQScan
import XCTest
@testable import DiskMap

final class FolderMonitorTests: XCTestCase {
    private let subtree = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
    private let scope = FolderMonitor.Scope(root:"/tmp/tree", watchedRoot:"/private/tmp/tree",
                                            exclusions:["/tmp/tree/cache"])

    func testCoalescedChangeOnlyInvalidatesItsOwnReviews() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let index = try DiskIndex(root:folder,directory:folder.appendingPathComponent("cache"))
        let stream = FolderMonitor.Scope(root:index.root,watchedRoot:index.root,exclusions:[index.directory.path])
        var cache = CleanupReviewCache()
        for i in 0..<1_200 {
            let project = index.root + "/repo\(i)"
            let entry = MapEntry(name:".build",path:project + "/.build",kind:kindDir,
                                 bytes:100,device:1,inode:Int64(i + 1))
            let item = CleanupItem(entry:entry,category:.swift,project:project,files:1)
            cache.store(CleanupReview(assessment:.init(risk:.review,reason:"fixture")),for:item,index:index)
        }
        for name in ["unrelated","repo1"] {
            guard case let .change(path) = stream.event(index.root + "/" + name + "/",flags:subtree)
            else { return XCTFail("Expected a subtree change") }
            let removed = cache.invalidate(path,index:index)
            XCTAssertEqual(removed,name == "repo1" ? [index.root + "/repo1/.build"] : [])
        }
        XCTAssertEqual(cache.count,1_199)
    }

    func testCoalescedAndOrdinaryEventsUseTheSameAliasesAndExclusions() {
        let startup = FolderMonitor.Scope(root:"/",watchedRoot:"/",
                                          exclusions:StartupScan.exclusions(mounts:["/Volumes/External"]))
        XCTAssertEqual(startup.event("/System/Volumes/Data",flags:0),.ignored)
        XCTAssertEqual(startup.event("/System/Volumes/Data",flags:subtree),.change("/"))
        for flags in [subtree,0] {
            XCTAssertEqual(scope.event("/System/Volumes/Data/private/tmp/tree/repo/",flags:flags),.change("/tmp/tree/repo"))
            XCTAssertEqual(scope.event("/private/tmp/tree/cache/index",flags:flags),.ignored)
            XCTAssertEqual(scope.event("/tmp/tree/cache-copy",flags:flags),.change("/tmp/tree/cache-copy"))
            XCTAssertEqual(scope.event("/private/tmp/tree-other",flags:flags),.ignored)
            XCTAssertEqual(startup.event("/System/Volumes/Data/Volumes/External/tmp",flags:flags),.ignored)
            XCTAssertEqual(startup.event("/System/Volumes/Data/Users/a",flags:flags),.change("/Users/a"))
        }
    }

    func testCoalescedAncestorStaysWithinIndexAndNeverQueuesFullRefresh() {
        var queue = AutoRefreshQueue()
        for ancestor in ["/", "/private/tmp", "/private/tmp/tree", "/tmp/tree"] {
            guard case let .change(path) = scope.event(ancestor,flags:subtree)
            else { return XCTFail("Expected the indexed root") }
            XCTAssertEqual(path,scope.root)
            queue.add(path,root:scope.root)
        }
        XCTAssertNil(queue.takeNext())
    }

    func testStreamLossAlwaysWinsEvenOnExcludedPathsAndHistoryDoneIgnoresPath() {
        for flag in [kFSEventStreamEventFlagUserDropped,kFSEventStreamEventFlagKernelDropped,
                     kFSEventStreamEventFlagEventIdsWrapped,kFSEventStreamEventFlagRootChanged] {
            XCTAssertEqual(scope.event("/tmp/tree/cache",flags:subtree | UInt32(flag)),.lost)
            XCTAssertEqual(scope.event(nil,flags:UInt32(flag)),.lost)
        }
        XCTAssertEqual(scope.event(nil,flags:UInt32(kFSEventStreamEventFlagHistoryDone)),.historyDone)
        XCTAssertEqual(scope.event(nil,flags:subtree),.lost)
        XCTAssertEqual(scope.event("relative",flags:subtree),.lost)
        XCTAssertEqual(scope.event("/tmp/tree/cache/../repo",flags:subtree),.lost)
    }
}
