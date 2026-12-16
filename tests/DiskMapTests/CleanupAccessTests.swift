import Foundation
import XCTest
@testable import DiskMap

final class CleanupAccessTests: XCTestCase {
    func testSlowReadDoesNotBlockUnrelatedFoldersOrApproveNextCheck() {
        let gate = CleanupAccess(timeout:.milliseconds(200),limit:2)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let first = home + "/Documents/TestA", second = home + "/Documents/TestB"
        let release = DispatchSemaphore(value:0)
        defer { release.signal() }
        XCTAssertNil(gate.read(first) {
            _ = release.wait(timeout:.now()+5)
            return true
        })
        XCTAssertNil(gate.read(second) { XCTFail("Do not pile up blocked reads"); return true })
        XCTAssertEqual(gate.read(home + "/Other/TestC") { true },true)
        release.signal()
        let deadline = Date(timeIntervalSinceNow:2)
        var actual: Bool?
        repeat {
            Thread.sleep(forTimeInterval:0.01)
            actual = gate.read(first) { false }
        } while actual == nil && Date() < deadline
        XCTAssertEqual(actual,false)
    }

    func testOutstandingReadsAreBounded() {
        let gate = CleanupAccess(timeout:.milliseconds(100),limit:1)
        let release = DispatchSemaphore(value:0)
        defer { release.signal() }
        XCTAssertNil(gate.read("/slow/a") {
            _ = release.wait(timeout:.now()+5)
            return "first"
        })
        XCTAssertNil(gate.read("/other/b") { XCTFail("Worker cap exceeded"); return "second" })
    }
}
