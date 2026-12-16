import Darwin
import XCTest
@testable import DiskMap

final class ReclaimTests: XCTestCase {
    private let bytes: Int64 = 2 * 1024 * 1024
    private let fm = FileManager.default

    private func fixture() throws -> (URL,URL,URL) {
        let parent = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:parent,withIntermediateDirectories:false)
        addTeardownBlock { try FileManager.default.removeItem(at:parent) }
        let folders = ["a","b","c"].map { parent.appendingPathComponent($0) }
        for folder in folders { try fm.createDirectory(at:folder,withIntermediateDirectories:false) }
        var fs = statfs()
        guard statfs(parent.path,&fs) == 0, withUnsafeBytes(of:fs.f_fstypename,{ $0.starts(with:"apfs".utf8) }) else {
            throw XCTSkip("APFS metadata is required")
        }
        let data = folders[0].appendingPathComponent("source")
        try Data(repeating:0x5a,count:Int(bytes)).write(to:data)
        let writer = try FileHandle(forWritingTo:data)
        try writer.synchronize()
        try writer.close()
        return (folders[0],folders[1],folders[2])
    }

    func testSingleFileAndFolderAgreeWithoutFollowingSymlinks() throws {
        let (a,b,_) = try fixture()
        let file = a.appendingPathComponent("source").path
        try fm.createSymbolicLink(atPath:b.appendingPathComponent("pointer").path,withDestinationPath:a.path)
        let folders = try ReclaimInventory.measure(paths:[a.path,b.path])
        XCTAssertEqual(folders.estimate(for:[a.path,b.path]),ReclaimEstimate(bytes:bytes,uncertain:false))
        XCTAssertEqual(folders.estimate(for:[b.path])?.bytes,0)
        let single = try ReclaimInventory.measure(paths:[file])
        XCTAssertEqual(single.estimate(for:[file]),folders.estimate(for:[a.path]))
        XCTAssertNil(single.estimate(for:[a.path]))
        XCTAssertThrowsError(try ReclaimInventory.measure(paths:[a.path,file]))
        XCTAssertThrowsError(try ReclaimInventory.measure(paths:[a.path,a.path]))
        let missing = b.appendingPathComponent("gone").path
        let mixed = try ReclaimInventory.measure(paths:[a.path,missing])
        XCTAssertNil(mixed.estimate(for:[missing,a.path]))
        XCTAssertEqual(mixed.estimate(for:[a.path])?.bytes,bytes)
    }

    func testClonedAndHardLinkedGroupRequiresAllNames() throws {
        let (a,b,c) = try fixture()
        let source = a.appendingPathComponent("source"), copy = b.appendingPathComponent("copy")
        guard clonefile(source.path,copy.path,0) == 0 else { throw XCTSkip("clonefile unsupported") }
        try fm.linkItem(at:copy,to:c.appendingPathComponent("other"))
        let all = [a.path,b.path,c.path]
        let inventory = try ReclaimInventory.measure(paths:all)
        for excluded in all {
            let subset = Set(all.filter { $0 != excluded })
            XCTAssertEqual(inventory.estimate(for:subset)?.bytes,0)
            let reduced = try ReclaimInventory.measure(paths:Array(subset))
            XCTAssertEqual(reduced.estimate(for:subset)?.bytes,0)
        }
        let complete = try XCTUnwrap(inventory.estimate(for:Set(all)))
        if complete.uncertain && complete.bytes == 0 { throw XCTSkip("Clone reference metadata unavailable") }
        XCTAssertEqual(complete.bytes,bytes)
        XCTAssertTrue(complete.uncertain)
        XCTAssertEqual(inventory.estimate(for:[])?.bytes,0)
    }

    func testExternalLinkAndMultipleLinksWithinSelection() throws {
        let (a,b,_) = try fixture()
        let source = a.appendingPathComponent("source")
        try fm.linkItem(at:source,to:a.appendingPathComponent("inside"))
        try fm.linkItem(at:source,to:b.appendingPathComponent("other"))
        let inventory = try ReclaimInventory.measure(paths:[a.path,b.path])
        XCTAssertEqual(inventory.estimate(for:[a.path])?.bytes,0)
        XCTAssertEqual(inventory.estimate(for:[b.path])?.bytes,0)
        XCTAssertEqual(inventory.estimate(for:[a.path,b.path])?.bytes,bytes)
    }

    func testPartialCloneUsesOnlyPrivateBlocks() throws {
        let (a,b,_) = try fixture()
        let source = a.appendingPathComponent("source"), copy = b.appendingPathComponent("copy")
        guard clonefile(source.path,copy.path,0) == 0 else { throw XCTSkip("clonefile unsupported") }
        let file = try FileHandle(forWritingTo:copy)
        try file.write(contentsOf:Data(repeating:13,count:262144))
        try file.synchronize()
        try file.close()
        let inventory = try ReclaimInventory.measure(paths:[a.path,b.path])
        let one = try XCTUnwrap(inventory.estimate(for:[b.path]))
        XCTAssertGreaterThanOrEqual(one.bytes,262144)
        XCTAssertLessThan(one.bytes,bytes)
        XCTAssertTrue(one.uncertain)
    }

    func testReceiptPreservesSignedDifferenceAndMissingData() {
        let a = DiskSpace(total:1000,free:900), b = DiskSpace(total:1000,free:800)
        XCTAssertEqual(SpaceReceipt(folder:"/",bytes:500,before:a,after:b).delta,-100)
        XCTAssertNil(SpaceReceipt(folder:"/",bytes:500,before:nil,after:b).delta)
    }
}
