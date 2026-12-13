import Foundation

// Only numeric counters are exposed for paired, on-device estimator tests.
enum EstimateEvent {
    case scan(processed: Int, baseline: Int?, frontier: Int?, pending: Int, elapsed: Double)
    case prepare(total: Int), insert(processed: Int, elapsed: Double), search, links, commit
}

enum IndexStage: Int, CaseIterable {
    case scan, replace, insert, search, links, history, commit
}

// Blend a short, time-weighted throughput estimate with the cumulative rate.
// A long pause costs more than a burst of closely spaced callbacks.
struct Pace {
    private var count = 0
    private var time = 0.0
    private var recent: Double?
    private(set) var variability = 0.0

    mutating func update(_ processed: Int, elapsed: Double) -> Double? {
        guard processed > 0, processed >= count, elapsed > time, elapsed.isFinite else { return nil }
        let dt = elapsed - time
        let rate = Double(processed - count) / dt
        let average = Double(processed) / elapsed
        let last = time < 0.2 ? average : recent ?? average
        let weight = 1 - exp(-dt / 1.6)
        recent = time < 0.2 ? average : last + weight * (rate - last)
        variability += weight * (min(1, abs(rate - last) / average) - variability)
        count = processed
        time = elapsed
        return max(1, 0.55 * (recent ?? average) + 0.45 * average)
    }
}

final class RefreshProgress {
    private let report: ((IndexProgress) -> Void)?
    private let began: Double
    private let bulk: Bool
    private let oldCount: Int?
    private var stage = IndexStage.scan
    private var started: Double
    private var entries = 1
    private var linkCount: Int?
    private var highWater = 0.0
    private var pace = Pace()
    private var costs = [IndexStage:Double]()
    private var errors = [IndexStage:Double]()
    private var samples = [IndexStage:Double]()
    private var density: Double = 0.004
    private var storageBegan = 0.0
    private let scope: String?
    private var previousScan: Double?
    private var previousETA: Double?
    private var previousTime = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(_ db: Database, bulk: Bool, oldCount: Int? = nil, scope: String? = nil, report: ((IndexProgress) -> Void)?) throws {
        self.report = report
        self.bulk = bulk
        self.oldCount = oldCount
        self.scope = scope
        began = ProcessInfo.processInfo.systemUptime
        started = began
        try db.exec("""
            CREATE TABLE IF NOT EXISTS timings(bulk INTEGER PRIMARY KEY, ns_per_item INTEGER);
            CREATE TABLE IF NOT EXISTS stage_timings(
                bulk INTEGER, stage INTEGER, ns_per_unit INTEGER, relative_error INTEGER,
                PRIMARY KEY(bulk,stage));
            CREATE TABLE IF NOT EXISTS scan_profiles(scope TEXT PRIMARY KEY, entries INTEGER, scan_ms INTEGER);
            """)
        if let scope, let oldCount, oldCount >= 4096 {
            let match = try Statement(db,"SELECT entries,scan_ms FROM scan_profiles WHERE scope=?")
            try match.bind(1,scope)
            if try match.next(), match.int(0) > 0 {
                let ratio = Double(oldCount) / Double(match.int(0))
                if (0.8...1.2).contains(ratio) {
                    previousScan = Double(match.int(1)) * ratio / 1000
                }
            }
        }
        let prior = try Statement(db, "SELECT ns_per_item FROM timings WHERE bulk=?")
        prior.bind(1,bulk ? 1 : 0)
        let fallback = bulk ? 2.1e-6 : 3.7e-6
        let cost = try prior.next() ? max(1e-7, min(0.01,Double(prior.int(0))/1e9)) : fallback
        // Migrate the last whole-storage cost until individual stages have run.
        costs = [.replace:cost * (bulk ? 0.09 : 0.53), .insert:cost * (bulk ? 0.41 : 0.44),
                 .search:bulk ? cost * 0.47 : 0, .links:bulk ? 12e-6 : 25e-6,
                 .history:0.015, .commit:bulk ? 0.12e-6 : 0.35e-6]
        let q = try Statement(db, "SELECT stage,ns_per_unit,relative_error FROM stage_timings WHERE bulk=?")
        q.bind(1,bulk ? 1 : 0)
        while try q.next() {
            if let key = IndexStage(rawValue:Int(q.int(0))) {
                costs[key] = max(1e-9,min(10,Double(q.int(1))/1e9))
                errors[key] = min(1,max(0,Double(q.int(2))/1000))
            } else if q.int(0) == -1 {
                density = max(0,min(1,Double(q.int(1))/1e9))
            }
        }
    }

    private func units(_ step: IndexStage) -> Double {
        switch step {
        case .replace: return Double(oldCount ?? 0)
        case .links: return linkCount.map(Double.init) ?? density * Double(entries)
        case .history: return 1
        case .search: return bulk ? Double(entries) : 0
        default: return Double(entries)
        }
    }

    private func next(_ step: IndexStage) {
        let instant = now
        let count = units(stage)
        if count > 0 { samples[stage] = (instant - started) / count }
        stage = step
        started = instant
        pace = Pace()
        previousETA = nil
    }

    func scanning(processed: Int, baseline: Int?, frontier: Int?, pending: Int, elapsed: Double) {
        let event = EstimateEvent.scan(processed:processed, baseline:baseline, frontier:frontier,
                                       pending:pending, elapsed:elapsed)
        let rate = pace.update(processed, elapsed:elapsed)
        let total = Self.project(processed:processed, baseline:baseline, frontier:frontier, pending:pending)
        guard let total else {
            report?(IndexProgress(text:"스캔 중 · \(processed.formatted())개 확인 · 전체 항목 수 추정 중",
                                  fraction:highWater > 0 ? highWater : nil, rate:rate, event:event))
            return
        }
        entries = total
        let label = pending == 0 ? "스캔 완료 · \(processed.formatted()) / \(total.formatted())개"
            : "스캔 중 · \(processed.formatted()) / 약 \(total.formatted())개"
        let speed = rate ?? Double(processed) / max(0.001,elapsed)
        var left = Double(total - processed) / max(1,speed)
        if pending == 0 {
            previousETA = nil
        } else if let previousScan, let oldCount, processed < oldCount {
            // Directory density changes throughout a walk. A slow first branch
            // can be normal. Bound extrapolation using this folder's last run.
            left = Self.blend(live:left, elapsed:elapsed, previous:previousScan)
        }
        send(label, current:left, rate:rate, event:event, elapsed:elapsed,
             uncertainty:baseline == nil ? 0.48 : 0.16)
    }

    static func blend(live: Double, elapsed: Double, previous: Double) -> Double {
        guard previous > 0 else { return live }
        let expected = max(0,previous - elapsed)
        let correction = min(previous * 0.12, max(-previous * 0.12, live - expected))
        let overtime = max(0, elapsed - previous)
        let adapted = expected + 0.35 * correction
        return max(0, min(live, max(adapted, expected * 0.5) + overtime * 1.5),
                   min(expected * 0.9, max(0,adapted)))
    }

    static func project(processed: Int, baseline: Int?, frontier: Int?, pending: Int) -> Int? {
        if pending == 0 { return processed }
        guard let baseline, baseline > processed else { return frontier.flatMap { $0 > processed ? $0 : nil } }
        guard let frontier, frontier > processed else { return baseline }
        let fraction = min(1,Double(processed)/Double(baseline))
        let weight = 0.08 + 0.32 * fraction * fraction
        return max(processed + 1, baseline + Int(Double(frontier - baseline) * weight))
    }

    func prepare(total: Int, replacing: Bool) {
        entries = max(1,total)
        next(.replace)
        storageBegan = started
        send(replacing ? "기존 색인 교체 중" : "색인 저장 준비 중", event:.prepare(total:entries))
    }

    func inserting() { next(.insert) }

    func storing(processed: Int, elapsed: Double) {
        let rate = pace.update(processed, elapsed:elapsed)
        let seconds = Double(entries - processed) / max(1,rate ?? Double(processed)/max(0.001,elapsed))
        send("색인 저장 중 · \(processed.formatted()) / \(entries.formatted())개", current:seconds,
             rate:rate, event:.insert(processed:processed, elapsed:elapsed))
    }

    func search(links: Int) {
        linkCount = links
        next(.search)
        send("검색용 색인 구성 중", event:.search)
    }

    func retaining(_ processed: Int, _ total: Int) {
        let left = Double(total - processed) * (costs[.insert] ?? 0) * 2
        send("이전 색인 보존 중 · \(processed.formatted()) / \(total.formatted())개", current:left)
    }

    func links(_ count: Int) {
        linkCount = count
        next(.links)
        if count > 0 { send("하드 링크 용량 확인 중", event:.links) }
    }

    func linking(_ processed: Int) {
        guard let total = linkCount, let rate = pace.update(processed,elapsed:now - started) else { return }
        send("하드 링크 확인 중 · \(processed.formatted()) / \(total.formatted())개",
             current:Double(total - processed) / rate, rate:rate)
    }

    func history() {
        next(.history)
        send("용량 변화 기록 중")
    }

    func committing(_ db: Database) throws {
        next(.commit)
        if entries >= 4096 {
            if let scope, let rate = samples[.scan] {
                let profile = try Statement(db, "INSERT OR REPLACE INTO scan_profiles VALUES(?,?,?)")
                try profile.bind(1,scope); profile.bind(2,Int64(entries))
                profile.bind(3,Int64(rate * Double(entries) * 1000))
                try profile.run()
                try db.exec("DELETE FROM scan_profiles WHERE rowid IN (SELECT rowid FROM scan_profiles ORDER BY rowid DESC LIMIT -1 OFFSET 128)")
            }
            let legacy = try Statement(db,"INSERT OR REPLACE INTO timings VALUES(?,?)")
            legacy.bind(1,bulk ? 1 : 0)
            legacy.bind(2,Int64(min(0.01,max(1e-7,(started - storageBegan) / Double(entries))) * 1e9))
            try legacy.run()
            for (key,value) in samples {
                if key == .replace && units(key) < 4096 { continue }
                try record(db,key,value)
            }
            let mix = try Statement(db,"INSERT OR REPLACE INTO stage_timings VALUES(?,-1,?,0)")
            mix.bind(1,bulk ? 1 : 0)
            mix.bind(2,Int64(Double(linkCount ?? 0) / Double(entries) * 1e9))
            try mix.run()
        }
        send("변경 사항 적용 중 · 데이터베이스 커밋 중", event:.commit)
        started = now
    }

    // The duration of COMMIT can only be learned after it succeeds.
    func committed(_ db: Database) {
        guard entries >= 4096 else { return }
        try? record(db, .commit, (now - started) / Double(entries))
    }

    private func record(_ db: Database, _ key: IndexStage, _ observed: Double) throws {
        let previous = costs[key] ?? observed
        let weight = errors[key] == nil ? 1.0 : 0.55
        let value = previous + weight * (observed - previous)
        let delta = min(1,abs(previous - observed) / max(1e-9,observed))
        let spread = 0.6 * (errors[key] ?? 0.25) + 0.4 * delta
        let q = try Statement(db,"INSERT OR REPLACE INTO stage_timings VALUES(?,?,?,?)")
        q.bind(1,bulk ? 1 : 0); q.bind(2,Int64(key.rawValue))
        q.bind(3,Int64(min(10,max(1e-9,value)) * 1e9)); q.bind(4,Int64(spread * 1000))
        try q.run()
    }

    private func send(_ label: String, current: Double? = nil, rate: Double? = nil,
                      event: EstimateEvent? = nil, elapsed: Double? = nil, uncertainty: Double = 0) {
        guard let report else { return }
        var left = 0.0, spread = 0.0
        for key in IndexStage.allCases where key.rawValue >= stage.rawValue {
            let expected = units(key) * (costs[key] ?? 0)
            let seconds = key == stage ? current ?? expected : expected
            left += seconds
            spread += seconds * max(0.12,errors[key] ?? 0.30, key == stage ? pace.variability : 0)
        }
        let instant = now
        let age = elapsed ?? (instant - began)
        if let previousETA, left > 1, previousETA > instant, rate != nil {
            let weight = 1 - exp(-(instant - previousTime) / 0.65)
            left += (previousETA - instant - left) * (1 - max(0.35,weight))
        }
        previousTime = instant
        previousETA = age >= 0.8 ? instant + left : nil
        highWater = max(highWater, min(0.99,age / max(0.001,age + left)))
        let ready = age >= 0.8 && left.isFinite && left > 0
        report(IndexProgress(text:label, fraction:highWater,
                             deadline:ready ? Date().addingTimeInterval(left) : nil,
                             margin:min(left * 0.85, max(left * uncertainty, spread)), rate:rate, event:event))
    }
}
