import Foundation

/// Phase counts and optional whole-job estimate. Only a successful commit reaches 100%.
struct IndexProgress {
    let text: String
    let fraction: Double?
    var deadline: Date? = nil
    var margin: TimeInterval = 0
    var rate: Double? = nil
    var event: EstimateEvent? = nil

    func detail(at date: Date) -> String? {
        var parts = [String]()
        if let rate, rate.isFinite, rate > 0 { parts.append("초당 \(Int(rate.rounded()).formatted())개") }
        if let deadline, deadline > date {
            let time = deadline.formatted(date:.omitted, time:.standard)
            parts.append("\(time) 완료 예상")
            if margin >= 1 {
                let left = deadline.timeIntervalSince(date)
                parts.append("예상 범위 \(max(0, Int(left - margin)))~\(Int(ceil(left + margin)))초")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator:" · ")
    }

    func label(at date: Date) -> String {
        guard let deadline else { return text }
        let seconds = deadline.timeIntervalSince(date)
        if seconds <= 0 { return text + " · 예상 시간 경과, 작업 진행 중" }
        return text + " · 전체 " + Self.duration(seconds)
    }

    static func scanning(processed: Int, baseline: Int?, frontier: Int?, pending: Int,
                         elapsed: TimeInterval) -> Self {
        // A cached count is a useful baseline until the live tree outgrows it.
        let total = pending == 0 ? processed : [baseline, frontier].compactMap { $0 }.first { $0 > processed }
        guard let total else {
            return Self(text: "스캔 중 · \(processed.formatted())개 확인 · 전체 항목 수와 남은 시간 추정 중", fraction: nil)
        }
        let scanned = pending == 0
        let count = "\(processed.formatted()) / \(scanned ? "" : "약 ")\(total.formatted())개"
        let label = (scanned ? "스캔 완료 · " : "스캔 중 · ") + count
        let left = elapsed * Double(total - processed) / Double(max(1, processed))
        if scanned { return Self(text: label, fraction: 1) }
        let fraction = Double(processed) / Double(max(1, total))
        let eta = elapsed >= 0.8 ? duration(left) : "남은 시간 계산 중"
        return Self(text: label + " · " + eta, fraction: fraction)
    }

    private static func duration(_ seconds: Double) -> String {
        if seconds < 1 { return "1초 미만 남음" }
        let value = Int(ceil(seconds))
        if value < 60 { return "약 \(value)초 남음" }
        let minutes = value / 60
        if minutes < 60 { return "약 \(minutes)분 \(value % 60)초 남음" }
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
