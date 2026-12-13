import Foundation
import XCTest
@testable import DiskMap

final class CleanupSafetyTests: XCTestCase {
    private let now = Date(timeIntervalSinceNow: 172_800)
    private let old = Date()

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func git(_ root: URL, _ args: String...) throws {
        // The first Git invocation on a fresh hosted Mac may start developer
        // tools. Allow extra time for fixture setup only.
        let result = try CleanupCommand.run("/usr/bin/git", ["-C", root.path, "-c", "core.hooksPath=/dev/null"] + args,
                                            timeout:args.first == "init" ? 20 : 5)
        XCTAssertEqual(result.status, 0)
    }

    func testOnlyOwnReadDescriptorAtWatchedRootIsExcluded() throws {
        let root = "/demo/project"
        let selfWatch = "p\(getpid())\0\nf4\0ar\0tDIR\0n\(root)\0\n"
        func busy(_ extra: String, watching: String? = root) throws -> Bool {
            let data = Data(("p1\0\nfcwd\0n/other\0\n" + selfWatch + extra).utf8)
            return try CleanupProbe(lsofOutput:data,watchedRoot:watching).isOpen(root)
        }
        XCTAssertFalse(try busy(""))
        XCTAssertTrue(try busy("",watching:nil))
        XCTAssertTrue(try busy("",watching:"/demo"))
        XCTAssertTrue(try busy("p1\0\nf4\0ar\0tDIR\0n\(root)\0\n"))
        XCTAssertTrue(try busy("fcwd\0ar\0tDIR\0n\(root)\0\n"))
        XCTAssertTrue(try busy("f5\0au\0tDIR\0n\(root)\0\n"))
        XCTAssertTrue(try busy("f6\0ar\0tDIR\0n\(root)/.build\0\n"))
        XCTAssertTrue(try busy("f7\0ar\0tREG\0n\(root)/app.o\0\n"))
    }

    private func idle(_ path: String = "/unrelated") throws -> CleanupProbe {
        try CleanupProbe(lsofOutput: Data("p1\0\nfcwd\0n\(path)\0\n".utf8))
    }

    private func createBuild(_ root: URL) throws -> URL {
        let folder = root.appendingPathComponent("앱 [1]/.build")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("test".utf8).write(to: folder.appendingPathComponent("product"))
        return folder
    }

    func testIgnoredAndUntrackedRequiredIncludingNestedTrackedFile() throws {
        let repo = try fixture()
        try git(repo, "init", "-q")
        let build = try createBuild(repo)
        let probe = try idle(repo.path + "-copy/file")
        func risk(_ modified: Date?, regenerable: Bool = true) -> CleanupRisk {
            probe.assess(path: build.path, project: repo.path, regenerable: regenerable,
                         modified: modified, now: now).risk
        }
        XCTAssertEqual(risk(old), .review)
        try Data(".build/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        XCTAssertEqual(risk(old), .candidate)
        XCTAssertEqual(risk(nil), .unknown)
        XCTAssertEqual(risk(old, regenerable: false), .review)
        XCTAssertEqual(risk(now.addingTimeInterval(-3600)), .review)
        XCTAssertEqual(probe.assess(path: build.path, project: repo.path, regenerable: true,
                                    modified: old.addingTimeInterval(-172_800)).risk, .review)
        try git(repo, "add", "-f", "--", "앱 [1]/.build/product")
        XCTAssertEqual(risk(old), .protected)
        try git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "test")
        try git(repo, "rm", "-q", "--cached", "--", "앱 [1]/.build/product")
        XCTAssertEqual(risk(old), .protected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: build.appendingPathComponent("product").path))
    }

    func testLinkedWorktreeAndBusySiblingInTrueRepository() throws {
        let base = try fixture()
        let repo = base.appendingPathComponent("source"), linked = base.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, "init", "-q")
        try Data(".build/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        try git(repo, "add", ".gitignore")
        try git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "test")
        try git(repo, "worktree", "add", "-q", "--detach", linked.path)
        let build = try createBuild(linked)
        let project = build.deletingLastPathComponent().path
        XCTAssertEqual(try idle().assess(path: build.path, project: project, regenerable: true,
                                         modified: old, now: now).risk, .candidate)
        let probe = try idle(linked.resolvingSymlinksInPath().path + "/another-project/source")
        XCTAssertEqual(probe.assess(path: build.path, project: project, regenerable: true,
                                    modified: old, now: now).risk, .busy)
    }

    func testNestedRepositoryDoesNotMaskOuterTrackedFiles() throws {
        let root = try fixture()
        try git(root, "init", "-q")
        let repo = root.appendingPathComponent("nested")
        let folder = try createBuild(repo)
        try git(root, "add", "--", "nested")
        try git(repo, "init", "-q")
        try Data(".build/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        XCTAssertEqual(try idle().assess(path: folder.path, project: repo.path, regenerable: true,
                                         modified: old, now: now).risk, .protected)
    }

    func testSymlinksInvalidProjectsAndUnknownLocations() throws {
        let root = try fixture()
        let folder = try createBuild(root)
        let probe = try idle()
        func risk(_ path: String, _ project: String? = nil) -> CleanupRisk {
            probe.assess(path: path, project: project, regenerable: true, modified: old, now: now).risk
        }
        let alias = root.appendingPathComponent("alias")
        let leaf = root.appendingPathComponent("node_modules")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: folder)
        XCTAssertEqual(risk(alias.path + "/.build"), .protected)
        XCTAssertEqual(risk(leaf.path), .protected)
        XCTAssertEqual(risk("/"), .protected)
        XCTAssertEqual(risk("/System/Library/build"), .protected)
        XCTAssertEqual(risk(root.path + "/Documents"), .protected)
        XCTAssertEqual(risk(root.path + "/missing/build"), .unknown)
        XCTAssertEqual(risk(folder.path, root.path + "-other"), .protected)
        XCTAssertEqual(risk(folder.path), .review)
        try Data("not a repository".utf8).write(to: root.appendingPathComponent(".git"))
        XCTAssertEqual(risk(folder.path, root.path), .unknown)
    }

    func testRealOpenFileAndIncompleteSnapshots() throws {
        XCTAssertThrowsError(try CleanupProbe(lsofOutput: Data()))
        XCTAssertThrowsError(try CleanupProbe(lsofOutput: Data("p1\0\nfcwd\0n/test".utf8)))
        XCTAssertThrowsError(try CleanupProbe(lsofOutput: Data("p1\0\n".utf8)))
        XCTAssertThrowsError(try CleanupProbe(lsofOutput: Data("p1\0\nfcwd\0n/test\0\nf1\0tREG\0n???\0\n".utf8)))
        XCTAssertThrowsError(try CleanupProbe(lsofOutput: Data("p1\0\nfcwd\0n/test\0\nf2\0\n".utf8)))
        let root = try fixture()
        let folder = try createBuild(root)
        let url = folder.appendingPathComponent("product")
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let probe = try CleanupProbe.capture()
        XCTAssertTrue(probe.isOpen(url.path))
        XCTAssertFalse(probe.isOpen(url.path + "-copy"))
        XCTAssertEqual(probe.assess(path: folder.path, project: nil, regenerable: true,
                                    modified: old, now: now).risk, .busy)
    }

    func testCommandLimitsTimeoutAndCancellation() async throws {
        XCTAssertThrowsError(try CleanupCommand.run("/bin/echo", ["example"], limit: 2))
        XCTAssertThrowsError(try CleanupCommand.run("/bin/sleep", ["5"], timeout: 0.05))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CleanupCommand.run("/bin/echo", ["example"])
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled subprocess should not start.")
        } catch is CancellationError {}
    }
}
