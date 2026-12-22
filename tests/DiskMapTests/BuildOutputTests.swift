import Foundation
import XCTest
@testable import DiskMap

final class BuildOutputTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var root: URL!
    private var store: DiskIndex!
    private var idle: CleanupProbe!

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        root = base.appendingPathComponent("repo")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        let git = try CleanupCommand.run("/usr/bin/git",["-C",root.path,"init","-q"])
        XCTAssertEqual(git.status,0)
        try write(".gitignore",".build/\nbuild/\nnode_modules/\n")
        store = try DiskIndex(root:root,directory:base.appendingPathComponent("cache"))
        idle = try CleanupProbe(lsofOutput:Data("p1\0\nfcwd\0n/unrelated\0\n".utf8))
    }

    override func tearDownWithError() throws { try fm.removeItem(at:base) }

    private func write(_ name: String, _ text: String = "fixture") throws {
        let url = root.appendingPathComponent(name)
        try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(text.utf8).write(to:url)
    }

    private func catalog() throws -> [CleanupItem] {
        let old = Date(timeIntervalSinceNow:-4 * 86_400)
        for name in try fm.subpathsOfDirectory(atPath:root.path) where !name.hasPrefix(".git") {
            try fm.setAttributes([.modificationDate:old],ofItemAtPath:root.appendingPathComponent(name).path)
        }
        try store.refresh(store.root)
        return try CleanupCatalog.load(store,scope:store.root).items
    }

    private func swiftBuild() throws {
        try write("Package.swift")
        try write(".build/manifest.pif")
        try write(".build/workspace-state.json")
        try write(".build/checkouts/lib/.git/HEAD")
        try write(".build/checkouts/lib/node_modules/tool/file")
        try write(".build/out/Intermediates.noindex/XCBuildData/build.db")
        try write(".build/out/Products/Debug/app")
    }

    func testOnlyOutputMovesAndDependencyCheckoutStays() throws {
        try swiftBuild()
        let items = try catalog()
        XCTAssertEqual(items.map(\.id),[root.path + "/.build/out"])
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.files,2)
        let review = try CleanupReview.inspect(item,store:store,probe:idle)
        XCTAssertTrue(CleanupPlan.eligible(item,review:review),review.assessment.reason)
        XCTAssertTrue(CleanupPlan.unchanged(review,days:3))
        XCTAssertFalse(CleanupPlan.unchanged(review,days:7))
        let permit = try XCTUnwrap(review.permit)
        try TrashRequest(store:store,entry:item.entry,permit:permit).perform(batch:true) { url in
            try fm.moveItem(at:url,to:base.appendingPathComponent("moved"))
        }
        XCTAssertTrue(fm.fileExists(atPath:root.path + "/.build/checkouts/lib/.git/HEAD"))
        XCTAssertFalse(fm.fileExists(atPath:item.id))
        let remaining = try catalog()
        XCTAssertTrue(remaining.allSatisfy { !BatchEvidence.verifies($0) })
    }

    func testUnknownContentOrMissingMarkerBlocksPreviouslyApprovedMove() throws {
        try swiftBuild()
        let item = try XCTUnwrap(catalog().first)
        let review = try CleanupReview.inspect(item,store:store,probe:idle)
        let permit = try XCTUnwrap(review.permit)
        try fm.removeItem(at:root.appendingPathComponent(".build/manifest.pif"))
        XCTAssertThrowsError(try permit.validate(store,batch:true))
        try write(".build/manifest.pif")
        try write(".build/out/my-notes.txt")
        XCTAssertFalse(BatchEvidence.verifies(item))
        XCTAssertThrowsError(try permit.validate(store,batch:true))
    }

    func testSwiftPMAndXcodeNeverSelectOuterBuildOrArchive() throws {
        try write("Package.swift")
        try write(".build/build.db")
        try write(".build/arm64-apple-macosx/debug/description.json")
        try write("ios/build/sim/Build/Intermediates.noindex/XCBuildData/build.db")
        try write("ios/build/sim/Build/Products/app")
        try write("ios/build/release.xcarchive/Info.plist")
        let items = try catalog()
        XCTAssertEqual(Set(items.map(\.id)),[root.path + "/.build/arm64-apple-macosx",
                                          root.path + "/ios/build/sim/Build/Intermediates.noindex"])
        for item in items {
            let review = try CleanupReview.inspect(item,store:store,probe:idle)
            XCTAssertTrue(CleanupPlan.eligible(item,review:review),review.assessment.reason)
        }
        try write("ios/build/sim/Build/Intermediates.noindex/secret.p12")
        let updated = try XCTUnwrap(catalog().first { $0.category == .build })
        XCTAssertEqual(try CleanupReview.inspect(updated,store:store,probe:idle).batchEligible,false)
    }

    func testPackageMetadataNeedsBothMatchingLocksAndNoExtraSettings() throws {
        let lock = #"{"packages":{"node_modules/tool":{"version":"1","resolved":"https://registry.npmjs.org/tool/-/tool.tgz","integrity":"fixture"}}}"#
        try write("package.json")
        try write("package-lock.json",lock)
        try write("node_modules/.package-lock.json",lock)
        try write("node_modules/tool/package.json")
        try write("node_modules/tool/.pre-commit-config.yaml")
        let item = try XCTUnwrap(catalog().first)
        let review = try CleanupReview.inspect(item,store:store,probe:idle)
        XCTAssertTrue(CleanupPlan.eligible(item,review:review),review.assessment.reason)
        let permit = try XCTUnwrap(review.permit)
        try write("package-lock.json",lock.replacingOccurrences(of:"fixture",with:"different"))
        XCTAssertThrowsError(try permit.validate(store,batch:true))
        try write("package-lock.json",lock)
        try write("node_modules/local-only/package.json")
        XCTAssertFalse(BatchEvidence.verifies(item))
        try fm.removeItem(at:root.appendingPathComponent("node_modules/local-only"))
        try write("node_modules/.pre-commit-config.yaml")
        let manual = try XCTUnwrap(catalog().first)
        XCTAssertEqual(try CleanupReview.inspect(manual,store:store,probe:idle).batchEligible,false)
    }
}
