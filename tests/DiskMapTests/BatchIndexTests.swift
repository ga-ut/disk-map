import Darwin
import FSQScan
import XCTest
@testable import DiskMap

// These tests rename small synthetic folders into a sibling directory.
// No real Trash calls or changes to the user's map are made.
final class BatchIndexTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var index: DiskIndex!
    private var untouched: String { index.root + "/keep" }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let root = base.appendingPathComponent("root")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        index = try DiskIndex(root:root,directory:base.appendingPathComponent("cache"))
        for name in ["A_%/.build","B/node_modules","keep"] {
            let folder = root.appendingPathComponent(name)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            try Data(repeating:7,count:8192).write(to:folder.appendingPathComponent(name == "keep" ? "safe" : "generated"))
        }
    }

    override func tearDownWithError() throws { try fm.removeItem(at:base) }

    private func scan() throws -> [CleanupItem] {
        try index.refresh(index.root)
        return try CleanupCatalog.load(index,scope:index.root).items.sorted { $0.id < $1.id }
    }

    private func move(_ item: CleanupItem) throws {
        try fm.moveItem(atPath:item.id,toPath:base.appendingPathComponent(UUID().uuidString).path)
    }

    func testManyMovesKeepBoundedHistoryAndAllRemovalRecords() throws {
        let scope = index.root + "/projects"
        let count = MapHistory.nestedLimit + 20
        for number in 0..<count {
            let dir = URL(fileURLWithPath:scope + "/project-\(number)/.build")
            try fm.createDirectory(at:dir,withIntermediateDirectories:true)
            try Data([1]).write(to:dir.appendingPathComponent("output.o"))
        }
        let items = try scan().filter { DiskIndex.contained($0.id,in:scope) }
        XCTAssertEqual(items.count,count)
        let before = try index.page(scope)
        for item in items { try move(item) }
        try index.applyCleanupMoves(items)
        let after = try index.page(scope)
        XCTAssertEqual(after.total,0)
        XCTAssertEqual(after.details.scope,scope)
        XCTAssertEqual(after.details.changeCount,count)
        XCTAssertEqual(after.details.scanned,before.details.scanned)
        let db = try Database(index.url,write:false)
        let rows = try Statement(db,"SELECT count(*) FROM map_history WHERE path>=? AND path<?")
        try rows.bind(1,scope + "/"); try rows.bind(2,scope + "0")
        XCTAssertTrue(try rows.next())
        XCTAssertLessThanOrEqual(rows.int(0),Int64(MapHistory.nestedLimit))
    }

    func testTwoMovesKeepHistorySearchDatesAndHardLinkOwnership() throws {
        let shared = index.root + "/A_%/.build/shared"
        try Data(repeating:4,count:16384).write(to:URL(fileURLWithPath:shared))
        try fm.linkItem(atPath:shared,toPath:untouched + "/shared")
        let items = try scan()
        XCTAssertEqual(items.count,2)
        let before = try index.page(index.root)
        try index.refresh(untouched)
        let check = try index.page(untouched).details.scanned
        for item in items { try move(item) }
        try index.applyCleanupMoves(items)
        let after = try index.page(index.root)
        XCTAssertEqual(after.details.full,before.details.full)
        XCTAssertEqual(try index.page(untouched).details.scanned,check)
        XCTAssertEqual(Set(after.details.changes.filter(\.removed).map(\.path)),Set(items.map(\.id)))
        XCTAssertEqual(after.details.scope,index.root)
        XCTAssertTrue(try index.search("generated").isEmpty)
        XCTAssertEqual(try index.search("shared").map(\.path),[untouched + "/shared"])
        XCTAssertEqual(after.details.history.last?.bytes,after.total)
        XCTAssertTrue(try CleanupCatalog.load(index,scope:index.root).items.isEmpty)
        let clean = try DiskIndex(root:URL(fileURLWithPath:index.root),directory:base.appendingPathComponent("baseline"))
        try clean.refresh(clean.root)
        for path in [index.root,untouched] + items.map({ parentDir($0.id) }) {
            let actual = try index.page(path), expected = try clean.page(path)
            XCTAssertEqual(actual.total,expected.total)
            XCTAssertEqual(actual.files,expected.files)
            XCTAssertEqual(actual.folders,expected.folders)
            XCTAssertEqual(actual.details.history.last?.bytes,actual.total)
        }
        // A re-created output has its own identity, with a prior drop to zero.
        let first = try XCTUnwrap(items.first)
        try fm.createDirectory(atPath:first.id,withIntermediateDirectories:false)
        try Data([1]).write(to:URL(fileURLWithPath:first.id + "/new"))
        try index.refresh(first.id)
        XCTAssertEqual(try index.page(first.id).details.changes.first { $0.path == first.id }?.regrew,true)
    }

    func testOnlyRemovedBranchesLoseReadFailuresAndRetryMetadata() throws {
        let items = try scan()
        let first = try XCTUnwrap(items.first)
        let paths = [first.id + "/inside",first.id + "-extra",untouched]
        let db = try Database(index.url,write:true)
        try ReadIssueStore.insert(paths.map { ScanIssue(path:$0,code:EACCES) },in:db)
        try db.exec("UPDATE state SET errors=5; UPDATE map_info SET unknown_errors=2")
        for table in ["retained_paths","denied_paths"] {
            let insert = try Statement(db,"INSERT INTO \(table) VALUES(?,2)")
            for path in paths { try insert.bind(1,path); try insert.run() }
        }
        for item in items { try move(item) }
        try index.applyCleanupMoves(items)
        let after = try index.page(index.root)
        XCTAssertEqual(after.errors,4)
        XCTAssertEqual(after.details.unknownErrors,2)
        for table in ["retained_paths","denied_paths","read_errors","read_issue_codes"] {
            let remaining = try Statement(db,"SELECT path FROM \(table)")
            var names = Set<String>()
            while try remaining.next() { names.insert(remaining.text(0)) }
            XCTAssertEqual(names,Set(paths.dropFirst()))
        }
    }

    func testRecreatedOutputOrStaleIdentityKeepsEntireMapAndSource() throws {
        let items = try scan()
        let last = try XCTUnwrap(items.last)
        let old = try index.page(index.root)
        for item in items { try move(item) }
        try fm.createDirectory(atPath:last.id,withIntermediateDirectories:false)
        let replacement = URL(fileURLWithPath:last.id + "/replacement")
        try Data([1,2]).write(to:replacement)
        XCTAssertThrowsError(try index.applyCleanupMoves(items))
        XCTAssertEqual(try index.page(index.root).total,old.total)
        XCTAssertEqual(try index.search("generated").count,2)
        XCTAssertEqual(try Data(contentsOf:replacement),Data([1,2]))
        try index.refresh(last.id)
        try move(last)
        XCTAssertThrowsError(try index.applyCleanupMoves(items))
        XCTAssertTrue(try index.hasDirectory(last.id))
        XCTAssertTrue(try index.hasDirectory(try XCTUnwrap(items.first).id))
    }

    func testSingleUpdateRefusesChangedParentsAndDuplicateInputs() throws {
        let items = try scan()
        let target = try XCTUnwrap(items.first)
        let parent = parentDir(target.id)
        try move(target)
        XCTAssertThrowsError(try index.applyCleanupMoves([target,target]))
        XCTAssertTrue(try index.hasDirectory(target.id))
        let backup = base.appendingPathComponent("original")
        try fm.moveItem(atPath:parent,toPath:backup.path)
        try fm.createSymbolicLink(atPath:parent,withDestinationPath:backup.path)
        XCTAssertThrowsError(try index.applyCleanupMoves([target]))
        try fm.removeItem(atPath:parent)
        try fm.moveItem(atPath:backup.path,toPath:parent)
        try index.applyCleanupMoves([target])
        XCTAssertFalse(try index.hasDirectory(target.id))
        XCTAssertEqual(try index.page(index.root).details.scope,target.id)
        XCTAssertEqual(try index.search("generated").count,1)
    }
}
