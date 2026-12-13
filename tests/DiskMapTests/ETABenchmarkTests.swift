import Darwin
import Foundation
import XCTest
@testable import DiskMap

final class ETABenchmarkTests: XCTestCase {
    private struct EventSample {
        let time: Double
        let event: EstimateEvent?
        let deadline: Double?
        let margin: Double
    }

    private struct Score {
        let entries: Int
        let withinRange: Int
        let actualDuration: Double
        let sampleCount: Int
        let v06: Prediction
        let new: Prediction
        let stageSeconds: [String: Double]
        let error: String?

        func json() -> [String: Any] {
            ["entries":entries, "withinRange":withinRange, "actualDuration": actualDuration, "samples": sampleCount, "v06": v06.json(), "new": new.json(),
             "stageSeconds": stageSeconds, "error": error as Any? ?? NSNull()]
        }
    }

    private struct Prediction {
        let coverage: Int
        let pairedCoverage: Int
        let stale: Int
        let errors: [Double]

        var mae: Double? { errors.isEmpty ? nil : errors.reduce(0, +) / Double(errors.count) }
        var p90: Double? {
            guard !errors.isEmpty else { return nil }
            let sorted = errors.sorted()
            return sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.9)) - 1)]
        }
        var stalePercent: Double? { pairedCoverage == 0 ? nil : Double(stale) * 100 / Double(pairedCoverage) }

        func json() -> [String: Any] {
            ["coverage": coverage, "pairedCoverage": pairedCoverage, "stale": stale,
             "stalePercent": stalePercent as Any? ?? NSNull(),
             "mae": mae as Any? ?? NSNull(), "p90": p90 as Any? ?? NSNull()]
        }
    }

    /// Replays the v0.6 event formulas independently of wall clock and I/O.
    private struct V06Estimator {
        let bulk: Bool
        var cost: Double
        var entries = 1
        var preparedAt: Double?
        var deadline: Double?

        init(bulk: Bool) {
            self.bulk = bulk
            cost = bulk ? 1.4e-6 : 3.5e-6
        }

        mutating func apply(_ event: EstimateEvent?, at now: Double) {
            guard let event else { return }
            let left: Double
            let elapsed: Double
            switch event {
            case let .scan(processed, baseline, frontier, pending, scanElapsed):
                let total = pending == 0 ? processed : [baseline, frontier].compactMap { $0 }.first { $0 > processed }
                guard let total else { deadline = nil; return }
                left = scanElapsed * Double(total - processed) / Double(max(1, processed)) + Double(total) * cost
                elapsed = scanElapsed
            case let .prepare(total):
                entries = max(1, total)
                preparedAt = now
                left = Double(entries) * cost
                elapsed = now
            case let .insert(processed, insertElapsed):
                left = insertElapsed * Double(entries - processed) / Double(max(1, processed))
                    + Double(entries) * cost * (bulk ? 0.42 : 0.08)
                elapsed = now
            case .search:
                left = Double(entries) * cost * 0.4
                elapsed = now
            case .links:
                left = Double(entries) * cost * 0.09
                elapsed = now
            case .commit:
                left = Double(entries) * cost * 0.035
                deadline = now >= 0.8 && left.isFinite && left > 0 ? now + left : nil
                if entries >= 4096, let preparedAt {
                    let observed = (now - preparedAt) / Double(entries)
                    cost = floor(min(0.01, max(1e-7, observed)) * 1e9) / 1e9
                }
                return
            }
            // v0.6 drops an estimate as soon as it is not ready.
            deadline = elapsed >= 0.8 && left.isFinite && left > 0 ? now + left : nil
        }
    }

    func testV06SampleFormulasAndReadinessCutoff() throws {
        var model = V06Estimator(bulk: true)
        model.apply(.scan(processed: 100, baseline: 200, frontier: nil, pending: 1, elapsed: 0.5), at: 0.5)
        XCTAssertNil(model.deadline, "v0.6 has no ETA before the 0.8 second readiness cutoff")
        model.apply(.scan(processed: 100, baseline: 200, frontier: nil, pending: 1, elapsed: 1.0), at: 1)
        XCTAssertEqual(try XCTUnwrap(model.deadline), 1 + 1.0 + 200 * 1.4e-6, accuracy: 0.000001)
        model.apply(.scan(processed: 50, baseline: nil, frontier: nil, pending: 2, elapsed: 1.2), at: 1.2)
        XCTAssertNil(model.deadline, "An event without a usable estimate clears the v0.6 deadline")
        model.apply(.prepare(total: 5000), at: 2)
        model.apply(.insert(processed: 1250, elapsed: 1), at: 3)
        XCTAssertEqual(try XCTUnwrap(model.deadline), 3 + 3 + 5000 * 1.4e-6 * 0.42, accuracy: 0.000001)
        model.apply(.commit, at: 4)
        XCTAssertEqual(try XCTUnwrap(model.deadline), 4 + 5000 * 1.4e-6 * 0.035, accuracy: 0.000001)
        XCTAssertEqual(model.cost, 0.0004, accuracy: 0.000001)
    }

    func testPairedRefreshBenchmarkWhenOptedIn() throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootValue = env["FSQ_ETA_ROOT"], !rootValue.isEmpty else {
            throw XCTSkip("Set FSQ_ETA_ROOT to an existing scan fixture to run the opt-in ETA benchmark.")
        }
        let root = URL(fileURLWithPath: rootValue).standardizedFileURL.resolvingSymlinksInPath()
        let relative = env["FSQ_ETA_SCOPE"] ?? "subfolder"
        guard !relative.isEmpty, !relative.hasPrefix("/"),
              !relative.split(separator: "/").contains("..") else {
            throw XCTSkip("FSQ_ETA_SCOPE must name a relative subfolder.")
        }
        let scope = root.appendingPathComponent(relative).standardizedFileURL
        var scopeInfo = stat()
        guard lstat(scope.path, &scopeInfo) == 0, scopeInfo.st_mode & S_IFMT == S_IFDIR else {
            throw XCTSkip("The configured relative scan scope is unavailable.")
        }
        let runs = max(1, Int(env["FSQ_ETA_RUNS"] ?? "3") ?? 3)
        // Keep the database in a fresh temporary directory, never below the scanned root.
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("FSQ-ETA-\(UUID().uuidString)", isDirectory: true)
        guard !DiskIndex.contained(cache.resolvingSymlinksInPath().path,in:root.path), scope.path != root.path else {
            throw XCTSkip("Choose a non-root folder outside the temporary cache and a proper subfolder.")
        }
        defer { try? FileManager.default.removeItem(at: cache) }
        let index = try DiskIndex(root: root, directory: cache)

        var pairs = [[String: Any]]()
        var byMode = [String: [Score]]()
        var estimators = ["full": V06Estimator(bulk: true), "scope": V06Estimator(bulk: false)]
        for run in 1...runs {
            var pair = [String: Any](minimumCapacity: 3)
            pair["run"] = run
            for (mode, path) in [("full", root.path), ("scope", scope.path)] {
                var estimator = estimators[mode]!
                let outcome = measure(index: index, path: path, estimator: &estimator)
                XCTAssertNil(outcome.error)
                estimators[mode] = estimator
                pair[mode] = outcome.json()
                byMode[mode, default: []].append(outcome)
            }
            pairs.append(pair)
        }
        let summary = byMode.mapValues { aggregate($0).json() }
        let payload: [String: Any] = ["version": "paired-v0.6", "runs": runs,
                                      "full": summary["full"] ?? [:],
                                      "scope": summary["scope"] ?? [:], "pairs": pairs]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        print("ETABENCHMARK:" + String(decoding: data, as: UTF8.self))
    }

    private func measure(index: DiskIndex, path: String, estimator: inout V06Estimator) -> Score {
        estimator.deadline = nil
        estimator.preparedAt = nil
        let started = ProcessInfo.processInfo.systemUptime
        var samples = [EventSample]()
        var stageSeconds = [String: Double]()
        var currentStage = "setup"
        var stageAt = started
        var failureName: String?
        do {
            try index.refresh(path, scanProgress: { progress in
                let now = ProcessInfo.processInfo.systemUptime
                stageSeconds[currentStage, default: 0] += now - stageAt
                currentStage = self.stageName(progress.event)
                stageAt = now
                let remaining = progress.deadline?.timeIntervalSinceNow
                samples.append(EventSample(time: now - started, event: progress.event,
                                           deadline: remaining.map { now - started + $0 }, margin:progress.margin))
            })
        } catch let caught {
            // Keep diagnostics useful without disclosing the configured filesystem path.
            self.recordFailure(caught, into: &failureName)
        }
        let finished = ProcessInfo.processInfo.systemUptime
        stageSeconds[currentStage, default: 0] += finished - stageAt
        let duration = finished - started
        let sampleTimes = stride(from: 1.0, to: duration, by: 0.25).map { $0 }
        var cursor = 0, withinRange = 0
        var v06Deadlines = [Double?]()
        var newDeadlines = [Double?]()
        for sampleTime in sampleTimes {
            while cursor < samples.count, samples[cursor].time <= sampleTime {
                estimator.apply(samples[cursor].event, at: samples[cursor].time)
                cursor += 1
            }
            v06Deadlines.append(estimator.deadline)
            var latest: Double?
            if cursor > 0 { latest = samples[cursor - 1].deadline }
            if let latest, estimator.deadline != nil, abs(latest - duration) <= samples[cursor - 1].margin { withinRange += 1 }
            newDeadlines.append(latest)
        }
        // Commit between the last sample and completion still trains the next refresh.
        for sample in samples.dropFirst(cursor) { estimator.apply(sample.event,at:sample.time) }
        let (v06, new) = pairedScores(v06: v06Deadlines, new: newDeadlines,
                                      sampleTimes: sampleTimes, duration: duration)
        return Score(entries:estimator.entries, withinRange:withinRange, actualDuration: duration, sampleCount: sampleTimes.count,
                     v06: v06, new: new, stageSeconds: stageSeconds, error: failureName)
    }

    private func pairedScores(v06: [Double?], new: [Double?], sampleTimes: [Double], duration: Double)
        -> (Prediction, Prediction) {
        var v06Coverage = 0, newCoverage = 0
        var v06Stale = 0, newStale = 0
        var v06Errors = [Double](), newErrors = [Double]()
        for ((oldDeadline, newDeadline), time) in zip(zip(v06, new), sampleTimes) {
            if oldDeadline != nil { v06Coverage += 1 }
            if newDeadline != nil { newCoverage += 1 }
            guard let oldDeadline, let newDeadline else { continue }
            let remaining = duration - time
            if oldDeadline <= time { v06Stale += 1 }
            if newDeadline <= time { newStale += 1 }
            v06Errors.append(abs((oldDeadline - time) - remaining))
            newErrors.append(abs((newDeadline - time) - remaining))
        }
        return (Prediction(coverage: v06Coverage, pairedCoverage: v06Errors.count,
                           stale: v06Stale, errors: v06Errors),
                Prediction(coverage: newCoverage, pairedCoverage: newErrors.count,
                           stale: newStale, errors: newErrors))
    }

    private func aggregate(_ scores: [Score]) -> Score {
        let v06 = aggregatePrediction(scores.map(\.v06))
        let new = aggregatePrediction(scores.map(\.new))
        let allStages = scores.reduce(into: [String: Double]()) { result, score in
            for (key, value) in score.stageSeconds where !key.contains(".") { result[key, default: 0] += value }
        }
        let joinedErrors = scores.compactMap(\.error).joined(separator: "; ")
        return Score(entries:scores.reduce(0) { $0 + $1.entries }, withinRange:scores.reduce(0) { $0 + $1.withinRange },
                     actualDuration: scores.reduce(0) { $0 + $1.actualDuration } / Double(max(1, scores.count)),
                     sampleCount: scores.reduce(0) { $0 + $1.sampleCount }, v06: v06, new: new,
                     stageSeconds: allStages,
                     error: joinedErrors.isEmpty ? nil : joinedErrors)
    }

    private func aggregatePrediction(_ values: [Prediction]) -> Prediction {
        Prediction(coverage: values.reduce(0) { $0 + $1.coverage },
                   pairedCoverage: values.reduce(0) { $0 + $1.pairedCoverage },
                   stale: values.reduce(0) { $0 + $1.stale },
                   errors: values.flatMap(\.errors))
    }

    private func stageName(_ event: EstimateEvent?) -> String {
        guard let event else { return "callback" }
        switch event {
        case .scan: return "scan"
        case .prepare: return "prepare"
        case .insert: return "insert"
        case .search: return "search"
        case .links: return "links"
        case .commit: return "commit"
        }
    }

    private func recordFailure(_ caught: Error, into value: inout String?) {
        value = String(reflecting: type(of: caught))
    }
}
