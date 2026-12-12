import XCTest
import FSQScan
@testable import DiskMap

final class DiskMapTests: XCTestCase {
    func testStartupMountBoundaries() throws {
        let mounts = ["/", "/System/Volumes/Data", "/Volumes/Backup",
                      "/System/Volumes/Data/Library/Developer/Volumes/TestRuntime"]
        let skips = StartupScan.exclusions(mounts: mounts)
        XCTAssertTrue(skips.isSuperset(of: ["/System/Volumes", "/Volumes/Backup", "/dev",
                                          "/Library/Developer/Volumes/TestRuntime"]))
        XCTAssertFalse(skips.contains("/"))
        XCTAssertFalse(skips.contains("/Users"))
        XCTAssertFalse(skips.contains("/Library"))

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        for dir in ["skip", "keep/skip"] {
            let sub = root.appendingPathComponent(dir)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data([1]).write(to: sub.appendingPathComponent("file"))
        }
        let skip = root.appendingPathComponent("skip").path
        let result = scan([root.path], skippingDirectories: [skip])
        XCTAssertEqual(result.totals().files[0], 1)
        XCTAssertFalse(result.dirs.contains(skip))
        XCTAssertTrue(result.dirs.contains(root.appendingPathComponent("keep/skip").path))
        XCTAssertEqual(scan([skip]).totals().files[0], 1)
    }

    func testSnapshotAndTileArea() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sub = root.appendingPathComponent("folder")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let main = sub.appendingPathComponent("main")
        try Data(repeating: 42, count: 65536).write(to: main)
        try fm.linkItem(at: main, to: sub.appendingPathComponent("linked"))
        try Data(repeating: 31, count: 32768).write(to: root.appendingPathComponent("second"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("cycle"), withDestinationURL: root)
        let store = try DiskIndex(root: root, directory: root.appendingPathComponent(".cache"))
        try store.refresh(store.root)
        let snapshot = try store.page(store.root)
        XCTAssertEqual(snapshot.files, 4)
        XCTAssertEqual(snapshot.folders, 2)
        XCTAssertEqual(snapshot.total, snapshot.children[0].reduce(0) { $0 + snapshot.size($1) })
        let positive = snapshot.children[1].filter { snapshot.size($0) > 0 }
        XCTAssertEqual(positive.count, 1)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        let tiles = DiskLayout.tiles(snapshot, dir: 0, in: bounds)
        for tile in tiles.filter({ $0.level == 0 }) {
            let proportion = Double(snapshot.size(tile.id)) / Double(snapshot.total)
            XCTAssertEqual(tile.box.width * tile.box.height, 400000 * proportion, accuracy: 0.001)
        }
        XCTAssertTrue(tiles.contains { $0.level == 1 && $0.id == positive.first })
        XCTAssertThrowsError(try store.refresh(store.root, cancelled: { true }))
    }

    func testEmptyAndMissingDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try DiskIndex(root: root))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try DiskIndex(root: root, directory: root.appendingPathComponent(".cache"))
        try store.refresh(store.root)
        let data = try store.page(store.root)
        XCTAssertEqual(data.total, 0)
        XCTAssertTrue(DiskLayout.tiles(data, dir: 0, in: CGRect(x: 0, y: 0, width: 10, height: 10)).isEmpty)
    }
}

extension DiskMapTests {
    func testReuseTargetedChangesAndConsistentReaders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for name in ["A", "B"] { try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let data = Data(repeating: 42, count: 65536)
        let file = root.appendingPathComponent("B/original")
        try data.write(to: file)
        let cache = root.appendingPathComponent("cache")
        let index = try DiskIndex(root: root, directory: cache)
        try index.refresh(index.root)
        let before = try index.page(index.root)
        XCTAssertEqual(before.files, 1)
        let a = joinPath(index.root, "A"), other = joinPath(index.root, "B")
        let fileName = joinPath(other, "original")
        let linked = joinPath(a, "link")
        try fm.linkItem(atPath: fileName, toPath: linked)
        try data.write(to: root.appendingPathComponent("B/unseen"))
        let reopened = try DiskIndex(root: root, directory: cache)
        try reopened.refresh(reopened.root, onlyIfMissing: true)
        XCTAssertEqual(try reopened.page(index.root).files, 1)
        var readOld = false
        try reopened.refresh(a, progress: { message in
            if message == "변경 사항 적용 중" {
                readOld = (try? index.page(index.root).files) == 1
            }
        })
        XCTAssertTrue(readOld)
        XCTAssertEqual(try index.page(index.root).files, 2)
        XCTAssertEqual(try index.page(index.root).total, before.total)
        XCTAssertEqual(try index.page(a).total, before.total)
        XCTAssertEqual(try index.page(other).total, 0)
        try Data(repeating: 6, count: 262144).write(to: URL(fileURLWithPath: linked), options: [])
        try index.refresh(linked)
        XCTAssertGreaterThan(try index.page(a).total, before.total)
        let grown = try index.page(a).total
        try fm.removeItem(atPath: linked)
        try index.refresh(linked)
        XCTAssertEqual(try index.page(index.root).files, 1)
        XCTAssertEqual(try index.page(other).total, grown)
        try fm.removeItem(atPath: a)
        try index.refresh(a)
        XCTAssertEqual(try index.page(a).path, index.root)
        XCTAssertEqual(try index.page(index.root).folders, 2)
        try index.refresh(other)
        XCTAssertEqual(try index.page(index.root).files, 2)
        // Roll back even when cancellation arrives during persistence.
        try data.write(to: root.appendingPathComponent("B/would-change-count"))
        var applying = false
        XCTAssertThrowsError(try index.refresh(other, progress: { if $0 == "변경 사항 적용 중" { applying = true } },
                                             cancelled: { applying }))
        XCTAssertEqual(try index.page(index.root).files, 2)
    }
}

extension DiskMapTests {
    func testProgressUsesFrontierAfterGrowthPassesSavedBaseline() {
        let progress = IndexProgress.scanning(processed: 120, baseline: 100, frontier: 160,
                                             pending: 4, elapsed: 2)
        XCTAssertEqual(progress.fraction ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertTrue(progress.text.contains("120 / 약 160개"))
        XCTAssertFalse(progress.text.contains("120 / 약 100개"))
    }

    func testProgressCompletesAgainstActualCountAfterSubtreeShrinks() {
        let progress = IndexProgress.scanning(processed: 72, baseline: 100, frontier: 60,
                                             pending: 0, elapsed: 2)
        XCTAssertEqual(progress.fraction, 1)
        XCTAssertTrue(progress.text.contains("스캔 완료 · 72 / 72개"))
        XCTAssertFalse(progress.text.contains("남음"))
        XCTAssertFalse(progress.text.contains("100개"))
    }

    func testProgressDoesNotShowEarlyOrConflictingEta() {
        let early = IndexProgress.scanning(processed: 40, baseline: 100, frontier: 180,
                                           pending: 8, elapsed: 0.5)
        XCTAssertTrue(early.text.contains("40 / 약 100개"))
        XCTAssertTrue(early.text.contains("남은 시간 계산 중"))
        XCTAssertFalse(early.text.contains("남음"))

        let exhausted = IndexProgress.scanning(processed: 120, baseline: 100, frontier: nil,
                                               pending: 8, elapsed: 5)
        XCTAssertNil(exhausted.fraction)
        XCTAssertTrue(exhausted.text.contains("전체 항목 수와 남은 시간 추정 중"))
        XCTAssertFalse(exhausted.text.contains("남음"))
    }

    func testProgressShowsEtaForStableSavedBaseline() {
        let progress = IndexProgress.scanning(processed: 40, baseline: 100, frontier: nil,
                                             pending: 4, elapsed: 2)
        XCTAssertEqual(progress.fraction ?? 0, 0.4, accuracy: 0.0001)
        XCTAssertTrue(progress.text.contains("약 3초 남음"))
    }
}

extension DiskMapTests {
    func testGrowingDirectoryFrontierDoesNotPromiseImminentCompletion() {
        var estimate = FrontierEstimate()
        XCTAssertNil(estimate.update(processed: 54500, total: 55000, elapsed: 0.4))
        XCTAssertNil(estimate.update(processed: 124000, total: 124400, elapsed: 0.8))
        XCTAssertNil(estimate.update(processed: 170000, total: 190000, elapsed: 1.2))
        XCTAssertNil(estimate.update(processed: 175000, total: 190500, elapsed: 1.6))
        XCTAssertEqual(estimate.update(processed: 181000, total: 190000, elapsed: 2.2), 190000)
    }
}
