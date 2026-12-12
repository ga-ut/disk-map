import Foundation

/// Phase counts and optional whole-job estimate. Only a successful commit reaches 100%.
struct IndexProgress {
    let text: String
    let fraction: Double?
    var deadline: Date? = nil

    func label(at date: Date) -> String {
        guard let deadline else { return text }
        let seconds = deadline.timeIntervalSince(date)
        if seconds <= 0 { return text + " · 남은 시간 다시 계산 중" }
        return text + " · 전체 " + Self.duration(seconds)
    }

    static func scanning(processed: Int, baseline: Int?, frontier: Int?, pending: Int,
                         elapsed: TimeInterval, storageCost: Double = 0) -> Self {
        // A cached count is a useful baseline until the live tree outgrows it.
        let total = pending == 0 ? processed : [baseline, frontier].compactMap { $0 }.first { $0 > processed }
        guard let total else {
            return Self(text: "스캔 중 · \(processed.formatted())개 확인 · 전체 항목 수와 남은 시간 추정 중", fraction: nil)
        }
        let scanned = pending == 0
        let count = "\(processed.formatted()) / \(scanned ? "" : "약 ")\(total.formatted())개"
        let label = (scanned ? "스캔 완료 · " : "스캔 중 · ") + count
        let left = elapsed * Double(total - processed) / Double(max(1, processed)) + Double(total) * storageCost
        if scanned && storageCost == 0 { return Self(text: label, fraction: 1) }
        let fraction = Double(processed) / Double(max(1, total))
        if storageCost == 0 {
            let eta = elapsed >= 0.8 ? duration(left) : "남은 시간 계산 중"
            return Self(text: label + " · " + eta, fraction: fraction)
        }
        return estimate(label, elapsed: elapsed, left: left)
    }

    static func estimate(_ label: String, elapsed: Double, left: Double) -> Self {
        let ready = elapsed >= 0.8 && left.isFinite && left > 0
        return Self(text: ready ? label : label + " · 남은 시간 계산 중",
                    fraction: min(0.99, elapsed / max(elapsed + left, 0.001)),
                    deadline: ready ? Date().addingTimeInterval(left) : nil)
    }

    private static func duration(_ seconds: Double) -> String {
        if seconds < 1 { return "1초 미만 남음" }
        let value = Int(ceil(seconds))
        if value < 60 { return "약 \(value)초 남음" }
        let minutes = Int(ceil(seconds / 60))
        if minutes < 60 { return "약 \(minutes)분 남음" }
        return "약 \(minutes / 60)시간 \(minutes % 60)분 남음"
    }
}

// A frontier can grow just as fast as the number already scanned, particularly
// in deep trees. Such a sample can say "one second left" for most of a scan.
struct FrontierEstimate {
    private var previous: (processed: Int, total: Int, elapsed: TimeInterval)?
    private var steadySince: TimeInterval?

    mutating func update(processed: Int, total: Int?, elapsed: TimeInterval) -> Int? {
        guard let total, total > processed else {
            previous = nil
            steadySince = nil
            return nil
        }
        let last = previous
        previous = (processed, total, elapsed)
        guard let last, abs(total - last.total) <= max(1, processed - last.processed) / 3 else {
            steadySince = nil
            return nil
        }
        let since = steadySince ?? last.elapsed
        steadySince = since
        return elapsed - since >= 0.8 ? total : nil
    }
}

// Learn the local storage cost per entry separately for bulk and scoped updates.
// Initial weights are estimates. Ignore tiny updates dominated by fixed overhead.
final class RefreshProgress {
    private let report: ((IndexProgress) -> Void)?
    private let began = ProcessInfo.processInfo.systemUptime
    private let bulk: Bool
    private var cost: Double
    private var entries = 1
    private var storageBegan: TimeInterval = 0
    private var highWater = 0.0

    init(_ db: Database, bulk: Bool, report: ((IndexProgress) -> Void)?) throws {
        self.report = report
        self.bulk = bulk
        try db.exec("CREATE TABLE IF NOT EXISTS timings(bulk INTEGER PRIMARY KEY, ns_per_item INTEGER)")
        let rate = try Statement(db, "SELECT ns_per_item FROM timings WHERE bulk=?")
        rate.bind(1, bulk ? 1 : 0)
        cost = try rate.next() ? Double(rate.int(0)) / 1e9 : (bulk ? 1.4e-6 : 3.5e-6)
    }

    func scanning(processed: Int, baseline: Int?, frontier: Int?, pending: Int, elapsed: Double) {
        publish(.scanning(processed: processed, baseline: baseline, frontier: frontier, pending: pending,
                          elapsed: elapsed, storageCost: cost))
    }

    func prepare(total: Int, replacing: Bool) {
        entries = max(1, total)
        storageBegan = ProcessInfo.processInfo.systemUptime
        phase(replacing ? "기존 색인 교체 중" : "색인 저장 준비 중", remaining: 1)
    }

    func storing(processed: Int, elapsed: Double) {
        let remaining = elapsed * Double(entries - processed) / Double(max(1, processed))
        send("색인 저장 중 · \(processed.formatted()) / \(entries.formatted())개",
             left: remaining + Double(entries) * cost * (bulk ? 0.42 : 0.08))
    }

    func phase(_ label: String, remaining: Double) {
        send(label, left: Double(entries) * cost * remaining)
    }

    private func send(_ label: String, left: Double) {
        publish(.estimate(label, elapsed: ProcessInfo.processInfo.systemUptime - began, left: left))
    }

    private func publish(_ detail: IndexProgress) {
        guard let value = detail.fraction else { report?(detail); return }
        highWater = max(highWater, value)
        report?(IndexProgress(text: detail.text, fraction: highWater, deadline: detail.deadline))
    }

    func learn(_ db: Database) throws {
        guard entries >= 4096 else { return }
        let observed = (ProcessInfo.processInfo.systemUptime - storageBegan) / Double(entries)
        let record = try Statement(db, "INSERT OR REPLACE INTO timings VALUES(?,?)")
        record.bind(1, bulk ? 1 : 0)
        record.bind(2, Int64(min(0.01, max(1e-7, observed)) * 1e9))
        try record.run()
    }
}
