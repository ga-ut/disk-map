import Darwin
import Foundation
import XCTest
@testable import DiskMap

/// Uses only newly created temporary folders. Changes in free space also
/// include unrelated writes on the same APFS container, even for idle trials.
final class ReclaimBenchmarkTests: XCTestCase {
    private enum Fixture: String, CaseIterable {
        case independent, externalClone, bothClones, externalLink, bothLinks, modifiedClone, modifiedPair, packages
    }

    private struct Trial {
        let allocated, predicted, observed, idle: Int64
        let scanMS, selectionMS: Double
        var oldError: Int64 { abs(allocated - observed) }
        var newError: Int64 { abs(predicted - observed) }
    }

    private func emit(_ values: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: values, options: .sortedKeys)
        FileHandle.standardOutput.write(Data("RECLAIM_BENCH ".utf8) + data + Data([10]))
    }

    func testAPFSReclaim() throws {
        guard ProcessInfo.processInfo.environment["FSQ_RECLAIM_BENCHMARK"] == "1" else {
            throw XCTSkip("Set FSQ_RECLAIM_BENCHMARK=1 for the synthetic APFS deletion benchmark")
        }
        // An optional freshly mounted APFS image separates the test volume's
        // free-space counters from writes on the host startup volume.
        let volume = ProcessInfo.processInfo.environment["FSQ_RECLAIM_VOLUME"]
        let parent = (volume.map { URL(fileURLWithPath:$0,isDirectory:true) } ??
                      FileManager.default.temporaryDirectory).resolvingSymlinksInPath()
        var fs = statfs()
        guard statfs(parent.path, &fs) == 0,
              withUnsafeBytes(of: fs.f_fstypename, { $0.starts(with: "apfs".utf8) }) else {
            throw XCTSkip("The temporary directory must be on APFS")
        }
        var trials = [Trial]()
        for pass in 1...3 {
            for fixture in Fixture.allCases {
                guard let disk = DiskSpace.sample(parent.path), disk.free >= 512 * 1024 * 1024 else {
                    throw XCTSkip("At least 512 MiB of free space is required")
                }
                trials.append(try measure(fixture, pass: pass, in: parent))
            }
        }

        func average<T: BinaryInteger>(_ values: [T]) -> Double {
            values.reduce(0.0) { $0 + Double($1) } / Double(values.count)
        }
        let p90 = Int(ceil(Double(trials.count) * 0.9)) - 1
        try emit([
            "type": "summary", "count": trials.count,
            "old_mae_bytes": average(trials.map(\.oldError)),
            "new_mae_bytes": average(trials.map(\.newError)),
            "old_p90_bytes": trials.map(\.oldError).sorted()[p90],
            "new_p90_bytes": trials.map(\.newError).sorted()[p90],
            "idle_mean_abs_bytes": average(trials.map { abs($0.idle) }),
            "idle_max_abs_bytes": trials.map { abs($0.idle) }.max() ?? 0,
            "scan_median_ms": trials.map(\.scanMS).sorted()[trials.count / 2],
            "selection_median_ms": trials.map(\.selectionMS).sorted()[trials.count / 2]
        ])
    }

    private func measure(_ fixture: Fixture, pass: Int, in parent: URL) throws -> Trial {
        let root = parent.appendingPathComponent("disk-map-reclaim-" + UUID().uuidString)
        guard mkdir(root.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = try create(fixture, in: root)
        let paths = folders.map(\.path)
        let allocated = try allocatedBytes(paths)
        let start = ProcessInfo.processInfo.systemUptime
        let inventory = try ReclaimInventory.measure(paths: paths)
        let scanned = ProcessInfo.processInfo.systemUptime
        let estimate = try XCTUnwrap(inventory.estimate(for: Set(paths)))
        let selected = ProcessInfo.processInfo.systemUptime

        func free() throws -> Int64 { try XCTUnwrap(DiskSpace.sample(root.path)).free }
        func settled() throws -> Int64 {
            Thread.sleep(forTimeInterval: 0.65)
            var readings = [try free()]
            for _ in 0..<4 {
                Thread.sleep(forTimeInterval: 0.05)
                readings.append(try free())
            }
            return readings.sorted()[2]
        }
        // Match the idle sampling interval to the deletion window. Preserve
        // negative readings and report drift separately, without correcting it.
        let idleStart = try settled()
        let before = try settled()
        for folder in folders { try FileManager.default.removeItem(at: folder) }
        let immediate = try free()
        let after = try settled()
        let trial = Trial(allocated: allocated, predicted: estimate.bytes, observed: after - before,
                          idle: before - idleStart, scanMS: (scanned - start) * 1000,
                          selectionMS: (selected - scanned) * 1000)
        try emit([
            "type": "trial", "case": fixture.rawValue, "pass": pass,
            "allocated_bytes": trial.allocated, "estimated_bytes": trial.predicted,
            "uncertain": estimate.uncertain, "measured_bytes": trial.observed,
            "immediate_bytes": immediate - before, "idle_bytes": trial.idle,
            "old_abs_error_bytes": trial.oldError, "new_abs_error_bytes": trial.newError,
            "scan_ms": trial.scanMS, "selection_ms": trial.selectionMS
        ])
        return trial
    }

    /// One du invocation counts a shared hard-linked inode once across all selected roots.
    private func allocatedBytes(_ paths: [String]) throws -> Int64 {
        let du = Process(), pipe = Pipe()
        du.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        du.arguments = ["-skc"] + paths
        du.standardOutput = pipe
        try du.run()
        du.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let total = output.split(separator: "\n").last?.split(whereSeparator: \.isWhitespace).first
        guard du.terminationStatus == 0, let total, let kib = Int64(total) else {
            throw POSIXError(.EIO)
        }
        return kib * 1024
    }

    private func create(_ fixture: Fixture, in root: URL) throws -> [URL] {
        func directory(_ url: URL) throws -> URL {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        func clone(_ source: URL, _ target: URL) throws {
            guard clonefile(source.path, target.path, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let first = try directory(root.appendingPathComponent("first"))
        let second = try directory(root.appendingPathComponent("second"))
        let original = first.appendingPathComponent("data")
        let copy = second.appendingPathComponent("data")
        var chunk = Data(count: 1024 * 1024)
        chunk.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        if fixture == .packages {
            // 256 retained package files, 256 clones, 2,048 private small files.
            for index in 0..<256 {
                let source = second.appendingPathComponent("package-\(index)")
                try chunk.prefix(128 * 1024).write(to: source)
                let module = try directory(first.appendingPathComponent("module-\(index)"))
                try clone(source, module.appendingPathComponent("shared"))
                for part in 0..<8 {
                    try chunk.prefix(8 * 1024).write(to: module.appendingPathComponent("part-\(part)"))
                }
            }
            return [first]
        }
        try chunk.write(to: original)
        let handle = try FileHandle(forWritingTo: original)
        try handle.seekToEnd()
        for _ in 1..<48 { try handle.write(contentsOf: chunk) }
        try handle.synchronize()
        try handle.close()
        switch fixture {
        case .externalClone, .bothClones, .modifiedClone, .modifiedPair:
            try clone(original, copy)
            if fixture == .modifiedClone || fixture == .modifiedPair {
                let writer = try FileHandle(forWritingTo: copy)
                chunk[0] ^= 0xff
                for _ in 0..<12 { try writer.write(contentsOf: chunk) }
                try writer.synchronize()
                try writer.close()
                return fixture == .modifiedPair ? [first,second] : [second]
            }
        case .externalLink, .bothLinks:
            try FileManager.default.linkItem(at: original, to: copy)
        case .independent, .packages:
            break
        }
        return fixture == .bothClones || fixture == .bothLinks ? [first, second] : [first]
    }
}
