import Foundation
import XCTest
import FSQScan
@testable import DiskMap

final class CleanupReviewCacheTests: XCTestCase {
    private let now = Date(timeIntervalSince1970:1_800_000_000)
    private var base: URL!
    private var index: DiskIndex!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        index = try DiskIndex(root:root,directory:base.appendingPathComponent("cache"))
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at:base) }

    private func item(_ relative: String = "repo/.build", project: String = "repo", category: CleanupKind = .swift,
                      kind: UInt8 = kindDir, device: Int64 = 1, inode: Int64 = 2, bytes: Int64 = 100, files: Int64 = 3) -> CleanupItem {
        let path = index.root + "/" + relative
        let entry = MapEntry(name:baseName(path),path:path,kind:kind,bytes:bytes,device:device,inode:inode)
        return CleanupItem(entry:entry,category:category,project:index.root + "/" + project,files:files)
    }

    private func review(_ item: CleanupItem, _ risk: CleanupRisk = .candidate) -> CleanupReview {
        let permit = risk == .candidate ? CleanupPermit(item:item,signature:Data([1,2,3])) : nil
        return CleanupReview(assessment:.init(risk:risk,reason:"fixture"),permit:permit)
    }

    func testMonitoredReopenPreservesOnlyStableResultsWithoutRenewingPermission() throws {
        let target = item()
        var cache = CleanupReviewCache()
        var saved = review(target)
        saved.modified = now.addingTimeInterval(-172_800)
        saved.inspectedAt = now
        cache.store(saved,for:target,index:index,now:now)
        for age in [600.0,1_200,86_399] {
            let display = try XCTUnwrap(cache.lookup(target,index:index,now:now.addingTimeInterval(age),monitored:true))
            XCTAssertEqual(display.assessment.risk,.candidate)
            XCTAssertEqual(display.inspectedAt,now)
            XCTAssertNil(display.permit)
            XCTAssertEqual(cache.permitDeadline(target.id,index:index),now.addingTimeInterval(600))
        }
        XCTAssertNil(cache.lookup(target,index:index,now:now.addingTimeInterval(86_400),monitored:true))
        cache.store(saved,for:target,index:index,now:now)
        XCTAssertEqual(cache.invalidate(target.id + "/new",index:index),[target.id])
        XCTAssertNil(cache.lookup(target,index:index,now:now.addingTimeInterval(601),monitored:true))
        for risk: CleanupRisk in [.busy,.unknown] {
            var transient = review(target,risk)
            transient.inspectedAt = now
            cache.store(transient,for:target,index:index,now:now)
            XCTAssertNil(cache.lookup(target,index:index,now:now.addingTimeInterval(10),monitored:true))
        }
    }

    func testReviewExpiryUsesInspectionTimeAndNeverExtendsOnLookup() {
        let target = item()
        for (risk,lifetime): (CleanupRisk,TimeInterval) in [
            (.candidate,600), (.review,120), (.protected,120), (.busy,10), (.unknown,10)
        ] {
            var cache = CleanupReviewCache()
            cache.store(review(target,risk),for:target,index:index,now:now)
            let deadline = risk == .candidate ? now.addingTimeInterval(lifetime) : nil
            XCTAssertEqual(cache.permitDeadline(target.id,index:index),deadline)
            let hit = cache.lookup(target,index:index,now:now.addingTimeInterval(lifetime - 1))
            XCTAssertEqual(hit?.assessment.risk,risk)
            XCTAssertEqual(hit?.permit?.signature,risk == .candidate ? Data([1,2,3]) : nil)
            XCTAssertEqual(cache.permitDeadline(target.id,index:index),deadline)
            XCTAssertNil(cache.lookup(target,index:index,now:now.addingTimeInterval(lifetime)))
            XCTAssertNil(cache.permitDeadline(target.id,index:index))
            XCTAssertEqual(cache.count,0)
        }
        var cache = CleanupReviewCache()
        cache.store(review(target),for:target,index:index,now:now)
        XCTAssertNil(cache.lookup(target,index:index,now:now.addingTimeInterval(-1)))
        XCTAssertFalse(FileManager.default.fileExists(atPath:index.url.path))
    }

    func testChangedIdentityOrMetadataInvalidatesOnlyThisIndex() throws {
        let target = item()
        let other = try DiskIndex(root:URL(fileURLWithPath:index.root),directory:base.appendingPathComponent("other"))
        var cache = CleanupReviewCache()
        cache.store(review(target),for:target,index:other,now:now)
        XCTAssertNil(cache.lookup(target,index:index,now:now))
        for changed in [item(inode:3),item(device:2),item(kind:kindFile),item(bytes:99),item(files:4),
                        item(project:"other"),item(category:.build)] {
            cache.store(review(target),for:target,index:index,now:now)
            XCTAssertNil(cache.lookup(changed,index:index,now:now))
            XCTAssertNil(cache.lookup(target,index:index,now:now))
            XCTAssertNotNil(cache.lookup(target,index:other,now:now))
        }
        cache.store(review(item(inode:9)),for:target,index:index,now:now)
        XCTAssertNil(cache.lookup(target,index:index,now:now))
        XCTAssertEqual(cache.invalidate(index.root,index:index),[])
        XCTAssertNotNil(cache.lookup(target,index:other,now:now))
    }

    func testEventsInvalidateOverlappingBranchesAndRelevantProjectControls() {
        let target = item(), sibling = item("repo/build",category:.build)
        let other = item("repo-copy/.build",project:"repo-copy")
        let events = [
            ("repo/.build/output.o", [target.id]),
            ("repo/.build", [target.id]),
            ("repo", [target.id,sibling.id]),
            ("repo/.git/index", [target.id,sibling.id]),
            ("repo/.gitignore", [target.id,sibling.id]),
            ("repo/Package.swift", [target.id,sibling.id]),
            ("repo/App.xcodeproj/project.pbxproj", [target.id,sibling.id]),
            ("repo/src/readme.md", []),
            ("repo/.build-old", [])
        ]
        for (relative,expected) in events {
            var cache = CleanupReviewCache()
            for value in [target,sibling,other] { cache.store(review(value),for:value,index:index,now:now) }
            let path = index.root + "/" + relative
            XCTAssertEqual(CleanupReviewCache.affected(target,by:path),expected.contains(target.id),relative)
            XCTAssertEqual(cache.invalidate(path,index:index),Set(expected),relative)
            XCTAssertNotNil(cache.lookup(other,index:index,now:now))
        }
    }

    func testBatchedChangesReturnOnlyEvictedIDsAndCapacityIsBounded() {
        let one = item(), two = item("repo/other/.build"), three = item("repo-copy/.build",project:"repo-copy")
        var cache = CleanupReviewCache(capacity:2)
        for (offset,value) in [one,two,three].enumerated() {
            cache.store(review(value),for:value,index:index,now:now.addingTimeInterval(Double(offset)))
        }
        XCTAssertEqual(cache.count,2)
        XCTAssertEqual(cache.invalidate(one.id,index:index),[])
        XCTAssertNil(cache.lookup(one,index:index,now:now.addingTimeInterval(3)))
        let events = (0..<1024).map { two.id + "/file\($0)" }
        XCTAssertEqual(cache.invalidate(paths:events,index:index),[two.id])
        XCTAssertEqual(cache.invalidate(paths:events,index:index),[])
        XCTAssertEqual(cache.count,1)
        cache.clear()
        XCTAssertEqual(cache.count,0)
        var disabled = CleanupReviewCache(capacity:0)
        disabled.store(review(one),for:one,index:index,now:now)
        XCTAssertEqual(disabled.count,0)
    }

    func testBurstPreservesUnrelatedReviewsAndOtherMaps() throws {
        let other = try DiskIndex(root:URL(fileURLWithPath:index.root),directory:base.appendingPathComponent("other"))
        let rows = (0..<1200).map { item("repo-\($0)/.build") }
        let nested = item("repo-4/.build/sub/build"), variant = item("REPO-4/.BUILD")
        var cache = CleanupReviewCache()
        for row in rows + [nested,variant] { cache.store(review(row),for:row,index:index,now:now) }
        cache.store(review(rows[4]),for:rows[4],index:other,now:now)
        let unrelated = (0..<1024).map { index.root + "/repo-\($0)/src/log" }
        for size in [1,8,9,1024] {
            XCTAssertEqual(cache.invalidate(paths:Array(unrelated.prefix(size)),index:index),[])
        }
        let snapshot = cache
        let paths = unrelated + [nested.id + "/file",index.root + "/repo-6/.git/index",
                                 rows[6].id,rows[6].id,"relative"]
        XCTAssertEqual(cache.invalidate(paths:paths,index:index),[rows[4].id,variant.id,nested.id,rows[6].id])
        XCTAssertEqual(cache.invalidate(paths:paths,index:index),[])
        XCTAssertEqual(cache.count,1199)
        XCTAssertEqual(snapshot.count,1203)
        XCTAssertNotNil(cache.lookup(rows[4],index:other,now:now))
        XCTAssertNotNil(cache.lookup(rows[40],index:index,now:now))
        cache.store(review(rows[4]),for:rows[4],index:index,now:now)
        XCTAssertEqual(cache.invalidate(index.root + "/repo-4",index:index),[rows[4].id])
        XCTAssertEqual(cache.invalidate("/",index:index).count,1198)
        XCTAssertEqual(cache.invalidate("/",index:other),[rows[4].id])
        XCTAssertEqual(cache.count,0)
    }

    func testRemovingOneBranchKeepsCachedDescendantsReachable() {
        let parent = item(), child = item("repo/.build/child/build")
        var cache = CleanupReviewCache(capacity:2)
        cache.store(review(parent,.busy),for:parent,index:index,now:now)
        cache.store(review(child),for:child,index:index,now:now)
        let later = now.addingTimeInterval(11)
        let other = item("repo-copy/build")
        cache.store(review(other),for:other,index:index,now:later)
        XCTAssertEqual(cache.invalidate(parent.id,index:index),[child.id])
        cache.clear()
        cache.store(review(parent),for:parent,index:index,now:later)
        XCTAssertEqual(cache.invalidate("/",index:index),[parent.id])
    }
}
