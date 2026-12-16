import AppKit
import FSQScan
import UserNotifications

struct DiskSpace: Equatable {
    let total: Int64
    let free: Int64
    var filled: Double { min(1, max(0, 1 - Double(free) / Double(max(1, total)))) }

    static func sample(_ path: String) -> Self? {
        var fs = statfs()
        guard statfs(path, &fs) == 0, fs.f_bsize > 0, fs.f_blocks > 0 else { return nil }
        let block = Int64(fs.f_bsize)
        guard fs.f_blocks <= UInt64(Int64.max / block), fs.f_bavail <= fs.f_blocks else { return nil }
        return Self(total: Int64(fs.f_blocks) * block, free: Int64(fs.f_bavail) * block)
    }

    static func settled(_ path: String) async -> Self? {
        try? await Task.sleep(nanoseconds:650_000_000)
        var samples = [Self]()
        for i in 0..<5 {
            if i > 0 { try? await Task.sleep(nanoseconds:50_000_000) }
            guard let reading = sample(path) else { return nil }
            samples.append(reading)
        }
        return samples.sorted { $0.free < $1.free }[2]
    }

    // Trash access may require separate macOS permission. Never treat a denial as 0.
    static func trashSize(at directory: URL) throws -> Int64 {
        let root = directory.path
        var ids = Set<UInt64>(), bytes: Int64 = 0
        var info = stat()
        guard lstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw IndexError("휴지통을 열 수 없습니다.")
        }
        let result = scan([root], threads: 1, keepEntries: false, skippingDirectories: StartupScan.exclusions(),
                          readLinkCounts: true, readIdentities: true, isCancelled: { Task.isCancelled }) { _, files in
            for file in files where !file.hasHardLinks || file.inode == 0 || ids.insert(file.inode).inserted {
                bytes += file.alloc
            }
        }
        try Task.checkCancellation()
        guard result.errors == 0 else { throw IndexError("휴지통의 일부 항목을 읽지 못했습니다. Finder에서 확인하세요.") }
        return bytes
    }
}

struct SpaceReceipt: Identifiable {
    let id = UUID()
    let folder: String
    let bytes: Int64
    let before: DiskSpace?
    let after: DiskSpace?
    var permanent = false
    var estimate: ReclaimEstimate?
    let time = Date()
    var delta: Int64? {
        guard let before, let after else { return nil }
        return after.free - before.free
    }
    static func deltaText(_ delta: Int64?) -> String {
        guard let delta else { return "측정 불가" }
        return (delta < 0 ? "−" : delta > 0 ? "+" : "") + byteText(abs(delta))
    }
}

struct LowSpaceGate {
    private(set) var low = false
    private var lastThreshold: Int64?
    mutating func check(free: Int64, threshold: Int64) -> Bool {
        let previous = low
        if free < threshold { low = true }
        else if threshold != lastThreshold || free >= threshold + min(threshold / 10, 1_000_000_000) { low = false }
        lastThreshold = threshold
        return low && !previous
    }
}

@MainActor
final class SpaceMonitor: ObservableObject {
    @Published private(set) var reading: DiskSpace?
    @Published private(set) var enabled: Bool
    @Published private(set) var threshold: Int
    @Published private(set) var low = false
    @Published private(set) var notice = ""
    private var gate = LowSpaceGate()
    private var timer: Timer?
    private let settings: UserDefaults
    private var notifications = false

    init(settings: UserDefaults = .standard) {
        self.settings = settings
        let value = settings.integer(forKey: "diskWarningGB")
        threshold = (1...500).contains(value) ? value : 10
        enabled = settings.bool(forKey: "watchStartupDisk")
        if enabled { start(request: false) }
    }
    func setThreshold(_ value: Int) {
        let next = max(1, min(500, value))
        guard threshold != next else { return }
        threshold = next
        settings.set(next, forKey: "diskWarningGB")
        if enabled { sample() }
    }
    func setEnabled(_ on: Bool) {
        guard enabled != on else { return }
        enabled = on
        settings.set(on, forKey: "watchStartupDisk")
        timer?.invalidate(); timer = nil
        gate = LowSpaceGate(); low = false; notifications = false; notice = ""
        if on { start(request: true) }
        else if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["disk-space-low"])
        }
    }
    private func start(request: Bool) {
        sample()
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        timer.tolerance = 6
        self.timer = timer
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.ga-ut.fsq.diskmap") == true else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            if request { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
            let value = await center.notificationSettings()
            guard enabled else { return }
            notifications = value.authorizationStatus == .authorized || value.authorizationStatus == .provisional
            notice = notifications ? "macOS 알림이 켜져 있습니다." : "시스템 알림이 꺼져 있어 앱과 메뉴 막대에서만 표시합니다."
            if low { notify() }
        }
    }
    func sample() {
        reading = DiskSpace.sample("/")
        guard enabled, let reading else { return }
        let crossing = gate.check(free:reading.free, threshold:Int64(threshold) * 1_000_000_000)
        low = gate.low
        if crossing { notify() }
    }
    private func notify() {
        guard notifications, enabled, let reading else { return }
        let content = UNMutableNotificationContent()
        content.title = "시동 디스크 공간 부족"
        content.body = "남은 공간은 \(byteText(reading.free))입니다. Disk Map에서 정리할 항목을 확인하세요."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:"disk-space-low",content:content,trigger:nil)) { _ in }
    }
}
