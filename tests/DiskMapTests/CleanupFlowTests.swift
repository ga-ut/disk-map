import XCTest
@testable import DiskMap

@MainActor
final class CleanupFlowTests: XCTestCase {
    private func waitFor(_ ready: () -> Bool) async throws {
        let limit = ProcessInfo.processInfo.systemUptime + 25
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < limit else { throw IndexError("cleanup timeout") }
            try await Task.sleep(nanoseconds:10_000_000)
        }
    }

    // Use real Git, the live-file probe and final permit validation. The only
    // substitute is the very last filesystem move, confined to this fixture.
    func testContinueAfterTwoMovesAndBlockChangedThirdCandidate() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let root = base.appendingPathComponent("repo")
        try fm.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:base) }
        let suite = "CleanupFlow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let git = try CleanupCommand.run("/usr/bin/git",["-C",root.path,"init","-q"],timeout:20)
        XCTAssertEqual(git.status,0)
        try Data(".build/\n".utf8).write(to:root.appendingPathComponent(".gitignore"))
        for i in 0..<3 {
            let project = root.appendingPathComponent("source\(i)")
            let dir = project.appendingPathComponent(".build")
            let file = dir.appendingPathComponent("output")
            try fm.createDirectory(at:dir,withIntermediateDirectories:true)
            try Data([7]).write(to:project.appendingPathComponent("Package.swift"))
            try Data(repeating:1,count:(i+1)*8192).write(to:file)
            for url in [file,dir] {
                try fm.setAttributes([.modificationDate:Date(timeIntervalSinceNow:-172_800)],ofItemAtPath:url.path)
            }
        }
        let ex = Explorer(directory:base.appendingPathComponent("cache"),defaults:defaults,watchChanges:false)
        ex.start(root)
        try await waitFor { ex.snapshot != nil && !ex.busy }
        let index = try XCTUnwrap(ex.index)
        let model = ex.cleanup
        ex.showingCleanup = true
        model.open(index,scope:index.root)
        defer { model.close() }
        try await waitFor { model.catalog != nil && model.progress == nil }
        let items = try XCTUnwrap(model.catalog?.items)
        XCTAssertEqual(items.count,3)
        model.close()
        model.open(index,scope:index.root)
        XCTAssertEqual(model.restored.count,3)
        // An unrelated build can fill the map's pending list while paused.
        // Data loss is still reported to the map but all events reached us.
        model.cancel()
        let edits = (1...5000).map { (index.root + "/other/file-\($0)",UInt64($0)) }
        ex.receiveChanges(edits,lost:nil,for:index)
        XCTAssertTrue(ex.changes.uncertain)
        XCTAssertEqual(model.completedCount,3)
        model.resume()
        XCTAssertNil(model.progress)
        XCTAssertEqual(model.completedCount,3)
        var moved: Int64 = 0
        for (offset,item) in items.enumerated() {
            let permit = try XCTUnwrap(model.reviews[item.id]?.permit, model.issue ?? "Expected a clean fixture")
            let request = try TrashRequest(store:index,entry:item.entry,permit:permit)
            let destination = base.appendingPathComponent("moved\(offset)")
            if offset == 2 {
                try Data("edited".utf8).write(to:URL(fileURLWithPath:item.id + "/output"))
            }
            ex.confirmTrash(request) { url in try FileManager.default.moveItem(at:url,to:destination) }
            try await waitFor { !ex.busy && !model.loading }
            XCTAssertTrue(ex.showingCleanup)
            XCTAssertFalse(ex.showingReceipt)
            XCTAssertNil(ex.failure)
            XCTAssertEqual(model.catalogReads,1)
            if offset < 2 {
                moved += item.bytes
                XCTAssertTrue(fm.fileExists(atPath:destination.path))
                XCTAssertFalse(fm.fileExists(atPath:item.id))
                XCTAssertEqual(model.movedCount,offset + 1)
                XCTAssertEqual(model.movedBytes,moved)
                XCTAssertEqual(model.catalog?.items.count,2 - offset)
                XCTAssertEqual(model.reviews.count,2 - offset)
                XCTAssertNil(model.issue)
            } else {
                XCTAssertFalse(fm.fileExists(atPath:destination.path))
                XCTAssertTrue(fm.fileExists(atPath:item.id))
                XCTAssertNotNil(model.issue)
                XCTAssertNil(model.reviews[item.id])
                XCTAssertEqual(model.movedCount,2)
                XCTAssertEqual(model.movedBytes,moved)
            }
        }
    }
}
