import XCTest
import FSQScan
@testable import DiskMap

final class GrowthTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var index: DiskIndex!
    private var project: String { index.root + "/.codex/worktrees/1234/project" }
    private var build: String { project + "/.build" }

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let root = temp.appendingPathComponent("root")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        index = try DiskIndex(root: root, directory: temp.appendingPathComponent("cache"))
        try fm.createDirectory(atPath: build, withIntermediateDirectories: true)
        try write(build, 8)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: temp) }

    private func write(_ path: String, _ blocks: Int) throws {
        try Data(repeating: 42, count: 4096 * blocks).write(to: URL(fileURLWithPath: path + "/data"))
    }

    private func change(_ path: String) throws -> SizeChange {
        try XCTUnwrap(index.page(index.root).details.changes.first { $0.path == path })
    }

    private func moveDay(_ daysAgo: Int) throws {
        let db = try Database(index.url, write: true)
        let past = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -daysAgo, to: Calendar.current.startOfDay(for: Date())))
        for table in ["map_history", "growth_day"] {
            let update = try Statement(db, "UPDATE \(table) SET day=?")
            update.bind(1, Int64(past.timeIntervalSince1970)); try update.run()
        }
    }

    func testNestedGrowthAndNewFolderCarryPathsAndComparableHistory() throws {
        try index.refresh(index.root)
        let original = try index.page(build).total
        try moveDay(7)
        let modules = project + "/node_modules"
        try fm.createDirectory(atPath: modules, withIntermediateDirectories: false)
        try write(modules, 5)
        try write(build, 30)
        try index.refresh(index.root)
        XCTAssertEqual(try change(modules).reason, .added)
        XCTAssertEqual(try change(build).reason, .measured)
        XCTAssertEqual(try change(build).before, original)
        let page = try index.page(project)
        let trend = try XCTUnwrap(page.details.historyChanges.first { $0.path == build })
        XCTAssertEqual(trend.days, 7)
        XCTAssertEqual(trend.delta, try change(build).delta)
        XCTAssertEqual(try index.page(build).details.history.count, 2)
        XCTAssertFalse(page.details.historyChanges.contains { $0.path == modules })
    }

    func testRecoveryDoesNotBecomeRegrowthOrAFalseDeletion() throws {
        let sibling = project + "/.build-alt"
        try fm.createDirectory(atPath: sibling, withIntermediateDirectories: false)
        try index.refresh(index.root)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: build)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: build) }
        try index.refresh(index.root)
        XCTAssertEqual(try change(build).reason, .incomplete)
        XCTAssertFalse(try change(project).reason.comparable)
        try moveDay(1)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: build)
        try write(sibling, 2)
        try index.refresh(index.root)
        XCTAssertEqual(try change(sibling).reason, .measured)
        XCTAssertEqual(try change(build).reason, .restored)
        XCTAssertEqual(try change(project).reason, .restored)
        XCTAssertFalse(try change(build).regrew)
        let trend = try index.page(project).details.historyChanges.first { $0.path == build }
        XCTAssertEqual(trend?.reason, .restored)
        try write(build, 20)
        try index.refresh(index.root)
        XCTAssertFalse(try change(build).regrew)
    }

    func testPartialRestorationIncludesDescendantsButNotNewPaths() throws {
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: project)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project) }
        try index.refresh(index.root)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project)
        try index.refresh(project)
        XCTAssertEqual(try change(build).reason, .restored)
        XCTAssertFalse(try change(build).reason.comparable)
    }

    func testSameDayDecreaseThenRegrowthAndExpiry() throws {
        try index.refresh(index.root)
        try write(build, 2)
        try index.refresh(index.root)
        XCTAssertLessThan(try change(build).delta, 0)
        try index.refresh(index.root)
        try write(build, 3)
        try index.refresh(index.root)
        XCTAssertTrue(try change(build).regrew)
        XCTAssertEqual(try index.page(build).details.history.count, 1)
        try moveDay(31)
        try write(build, 4)
        try index.refresh(index.root)
        XCTAssertFalse(try change(build).regrew)
    }

    func testRemovalThenRecreationAndPartialAncestorSnapshots() throws {
        try index.refresh(index.root)
        try fm.removeItem(atPath: build)
        try index.refresh(build)
        XCTAssertEqual(try change(build).reason, .removed)
        try index.refresh(index.root)
        try fm.createDirectory(atPath: build, withIntermediateDirectories: false)
        try write(build, 4)
        try index.refresh(build)
        XCTAssertTrue(try change(build).regrew)
        try write(build, 11)
        try index.refresh(build + "/data")
        for path in [index.root, project, build] {
            let page = try index.page(path)
            XCTAssertEqual(page.details.history.last?.bytes, page.total)
        }
    }

    func testFileRefreshPersistsSameDayRegrowthWithoutScanningSiblings() throws {
        try index.refresh(index.root)
        try write(build, 1)
        try index.refresh(build + "/data")
        try write(build, 9)
        try index.refresh(build + "/data")
        try index.refresh(index.root)
        let page = try index.page(build)
        XCTAssertTrue(page.details.changes.isEmpty)
        XCTAssertEqual(page.details.history.last?.regrew, true)
        XCTAssertEqual(try index.page(project).details.history.last?.regrew, true)
    }

    func testUnknownErrorsFromALegacyMapNeverCountAsGrowth() throws {
        try write(build, 0)
        try index.refresh(index.root)
        let db = try Database(index.url, write: true)
        try db.exec("DROP TABLE map_info; DROP TABLE growth_day; DROP TABLE growth_changes; UPDATE state SET errors=1")
        let oldDay = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date())))
        let insert = try Statement(db, "INSERT INTO map_history(day,path,bytes) VALUES(?,?,0)")
        insert.bind(1, Int64(oldDay.timeIntervalSince1970)); try insert.bind(2, build); try insert.run()
        try write(build, 7)
        try index.refresh(index.root)
        XCTAssertEqual(try change(build).reason, .uncertain)
        XCTAssertFalse(try change(build).regrew)
        XCTAssertEqual(try index.page(build).details.historyChanges.first?.reason, .uncertain)
        XCTAssertEqual(try index.page(build).errors, 0)
    }

    func testLegacyErrorsAllowNewBaselineOnlyInRecheckedBranch() throws {
        try index.refresh(index.root)
        try Database(index.url, write: true).exec("DROP TABLE map_info; UPDATE state SET errors=2")
        try write(build, 17)
        try index.refresh(project)
        XCTAssertEqual(try change(build).reason, .uncertain)
        try write(build, 29)
        try index.refresh(project)
        XCTAssertEqual(try change(build).reason, .measured)
        XCTAssertEqual(try index.page(index.root).errors, 2)
        try write(build, 37)
        try index.refresh(parentDir(project))
        XCTAssertEqual(try change(parentDir(project)).reason, .uncertain)
    }

    func testSampleDisplacementAndPartialChangesKeepDailyLimits() throws {
        let cache = index.root + "/Library/Caches"
        for n in 0..<(GrowthSample.limit + 5) {
            let dir = cache + "/item-\(n)"
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            if n < 270 { try write(dir, 1) }
        }
        try index.refresh(index.root)
        let displaced = cache + "/item-99"
        try write(displaced, 5)
        try index.refresh(index.root)
        XCTAssertEqual(try change(displaced).reason, .measured)
        XCTAssertFalse(try index.page(index.root).details.changes.contains { $0.removed })
        try index.refresh(displaced)
        let db = try Database(index.url, write: false)
        let count = try Statement(db, "SELECT count(*) FROM map_history")
        XCTAssertTrue(try count.next())
        XCTAssertLessThanOrEqual(count.int(0), 3 + Int64(MapHistory.nestedLimit))
    }

    func testLegacyMapRemainsReadableAndUpgradesOnRefresh() throws {
        try index.refresh(index.root)
        try write(build, 12)
        try index.refresh(index.root)
        let db = try Database(index.url, write: true)
        try db.exec("DROP TABLE growth_changes; DROP TABLE growth_day")
        XCTAssertEqual(try change(build).reason, .measured)
        XCTAssertEqual(try index.page(build).details.history.count, 1)
        try index.refresh(index.root)
        XCTAssertTrue(try index.page(build).details.changes.isEmpty)
    }
}
