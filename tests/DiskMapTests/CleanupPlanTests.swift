import Foundation
import FSQScan
import XCTest
@testable import DiskMap

final class CleanupPlanTests: XCTestCase {
    private func item(_ path: String, bytes: Int64 = 100, category: CleanupKind = .swift,
                      project: String? = "/fixture", inode: Int64 = 1, kind: UInt8 = kindDir,
                      files: Int64 = 2, name: String? = nil) -> CleanupItem {
        let entry = MapEntry(name:name ?? baseName(path),path:path,kind:kind,bytes:bytes,
                             device:3,inode:inode)
        return CleanupItem(entry:entry,category:category,project:project,files:files)
    }

    private func review(_ item: CleanupItem, risk: CleanupRisk = .candidate,
                        age: TimeInterval = 86_400, digestSize: Int = 32) -> CleanupReview {
        let inspected = Date(timeIntervalSince1970:1_800_000_000)
        return CleanupReview(assessment:.init(risk:risk,reason:"fixture"),
                             permit:CleanupPermit(item:item,signature:Data(repeating:1,count:digestSize)),
                             modified:inspected.addingTimeInterval(-age),inspectedAt:inspected)
    }

    private func reviews(_ items: [CleanupItem]) -> [String:CleanupReview] {
        Dictionary(uniqueKeysWithValues:items.map { ($0.id,review($0)) })
    }

    func testAllReadyOrSmallestNumberOfLargestItemsToMeetGoal() {
        let a = item("/fixture/a/.build",bytes:200)
        let b = item("/fixture/b/node_modules",bytes:200,category:.packages,inode:2)
        let c = item("/fixture/c/.next",bytes:500,category:.web,inode:3)
        let d = item("/fixture/d/target",bytes:100,category:.rust,inode:4)
        let items = [b,d,c,a], saved = reviews(items)
        for input in [items,Array(items.reversed())] {
            let all = CleanupPlan(items:input,reviews:saved)
            XCTAssertEqual(all.permits.map(\.item.id),[c.id,a.id,b.id,d.id])
            XCTAssertEqual(all.bytes,1_000)
            let goal = CleanupPlan(items:input,reviews:saved,targetBytes:600)
            XCTAssertEqual(goal.permits.map(\.item.id),[c.id,a.id])
            XCTAssertEqual(goal.bytes,700)
            let excluded = CleanupPlan(items:input,reviews:saved,excluded:[a.id],targetBytes:700)
            XCTAssertEqual(excluded.permits.map(\.item.id),[c.id,b.id])
            XCTAssertEqual(excluded.bytes,700)
            XCTAssertEqual(CleanupPlan(items:input,reviews:saved,targetBytes:2_000).bytes,1_000)
            XCTAssertTrue(CleanupPlan(items:input,reviews:saved,targetBytes:0).permits.isEmpty)
            XCTAssertTrue(CleanupPlan(items:input,reviews:saved,targetBytes:-1).permits.isEmpty)
        }
    }

    func testCurrentValidPermitIsRequiredEvenWithCandidateLabel() {
        let target = item("/fixture/client/.build")
        var noDate = review(target)
        noDate.modified = nil
        let invalid: [CleanupReview?] = [
            nil, review(target).forDisplayOnly, noDate,
            review(target,age:86_399), review(target,digestSize:31),
            review(target,risk:.busy), review(target,risk:.protected),
            review(target,risk:.unknown), review(target,risk:.review),
            review(item("/fixture/other/.build")), review(item(target.id,inode:123)),
            review(item(target.id,files:3)), review(item(target.id,bytes:1024)),
            review(item(target.id,category:.packages)), review(item(target.id,name:".next")),
            review(item(target.id,project:"/fixture/client"))
        ]
        for entry in invalid {
            XCTAssertFalse(CleanupPlan.eligible(target,review:entry))
        }
        XCTAssertTrue(CleanupPlan(items:[target],reviews:[:]).permits.isEmpty)
    }

    func testAmbiguousOrInconsistentItemsStayManualEvenWithPermit() {
        let invalid = [
            item("/fixture/build",category:.build), item("/fixture/DerivedData",category:.derived),
            item("/fixture/.gradle",category:.gradle), item("/fixture/app",category:.cache),
            item("/fixture/.next",category:.packages), item("/fixture/other",name:".build"),
            item("/fixture/.build",project:nil), item("/fixture/.build",project:"/"),
            item("/fixture-sibling/.build"), item("/fixture/../other/.build"),
            item("/fixture/.Git/.build"), item("/fixture/app.app/.build"), item("/fixture/.Trash/.build"),
            item("/fixture//.build"), item("/fixture/.build",inode:0),
            item("/fixture/.build",kind:kindLink), item("/fixture/.build",files:0),
            item("/fixture/.build",bytes:0), item("/fixture/.build",files:500_001)
        ]
        for target in invalid {
            XCTAssertFalse(CleanupPlan.allows(target))
            XCTAssertTrue(CleanupPlan(items:[target],reviews:reviews([target])).permits.isEmpty)
        }
    }

    func testOutermostOnlyAndVetoesProtectBothAncestorsAndDescendants() {
        let a = item("/fixture/client/.build",bytes:400)
        let nested = item(a.id + "/nested/.build",bytes:60,inode:2)
        let sibling = item("/fixture/client/.build-extra/.build",bytes:80,inode:3)
        let items = [nested,sibling,a], saved = reviews(items)
        let all = CleanupPlan(items:items + [a],reviews:saved)
        XCTAssertEqual(all.permits.map(\.item.id),[a.id,sibling.id])
        XCTAssertEqual(all.bytes,480)
        for excluded in [a.id,nested.id,a.id + "/other",a.id.uppercased()] {
            let plan = CleanupPlan(items:items,reviews:saved,excluded:[excluded])
            XCTAssertEqual(plan.permits.map(\.item.id),[sibling.id])
        }
        var veto = saved
        veto[nested.id] = review(nested,risk:.protected)
        XCTAssertEqual(CleanupPlan(items:items,reviews:veto).bytes,sibling.bytes)
        let alias = item("/fixture/CLIENT/.build",bytes:400,inode:4)
        XCTAssertTrue(CleanupPlan(items:[a,alias],reviews:reviews([a,alias])).permits.isEmpty)
    }

    func testTotalCannotWrap() {
        let items = [item("/fixture/a/.build",bytes:.max),item("/fixture/b/.build",inode:2)]
        let plan = CleanupPlan(items:items,reviews:reviews(items))
        XCTAssertEqual(plan.permits.count,1)
        XCTAssertEqual(plan.bytes,Int64.max)
    }
}
