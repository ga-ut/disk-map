import CryptoKit
import Darwin
import Foundation
import FSQScan

struct SimulatorState: Decodable {
    let name: String
    let state: String
    let dataPath: String
    let isAvailable: Bool
    let lastBootedAt: String?

    static func devices() throws -> [String: SimulatorState] {
        guard FileManager.default.isExecutableFile(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/simctl") else {
            throw IndexError("Xcode에서 시뮬레이터 상태를 확인해 주세요.")
        }
        let result = try CleanupCommand.run("/usr/bin/xcrun", ["simctl", "list", "devices", "-j"], timeout: 12)
        guard result.status == 0 else { throw IndexError("시뮬레이터 상태를 읽을 수 없습니다.") }
        struct List: Decodable { let devices: [String:[SimulatorState]] }
        let list = try JSONDecoder().decode(List.self, from: result.output)
        return Dictionary(list.devices.values.flatMap { $0 }.map { ($0.dataPath, $0) }, uniquingKeysWith: { a, _ in a })
    }

    var assessment: CleanupAssessment {
        if state != "Shutdown" { return .init(risk:.busy, reason:"\(name) · \(state) · 시뮬레이터가 종료되지 않았습니다.") }
        let boot = lastBootedAt.map { " · 마지막 부팅 " + $0.prefix(10) } ?? " · 마지막 부팅 기록 없음"
        return .init(risk:.review, reason:name + (isAvailable ? " · 종료됨" : " · 런타임 없음") + boot)
    }
}

struct CleanupPermit {
    let item: CleanupItem
    let signature: Data

    func validate(_ store: DiskIndex, batch: Bool = false) throws {
        let current = try CleanupReview.inspect(item, store:store, probe:CleanupProbe.capture(watchedRoot:store.root),
                                                devices:[:],batch:batch)
        guard current.assessment.risk == .candidate, let next = current.permit else {
            throw IndexError(current.assessment.reason)
        }
        guard next.signature == signature else { throw IndexError("검토한 뒤 하위 항목이 변경됐습니다. 다시 검사하세요.") }
    }
}

struct CleanupReview {
    let assessment: CleanupAssessment
    var permit: CleanupPermit?
    var modified: Date?
    var inspectedAt = Date()
    var batchEligible: Bool?

    var forDisplayOnly: Self {
        var copy = self
        copy.permit = nil
        return copy
    }

    static func sdkActivity(_ item:CleanupItem, cache:URL) -> CleanupAssessment {
        // Clang's SDK stat cache is an activity hint, not proof of disuse.
        let name = item.entry.name
        guard name.hasSuffix(".sdk"), let names = try? FileManager.default.contentsOfDirectory(atPath: cache.path)
        else { return .init(risk:.protected,reason:item.category.impact) }
        let prefix = String(name.dropLast(4)).lowercased() + "-"
        let dates = names.compactMap { filename -> Date? in
            guard filename.lowercased().hasPrefix(prefix), filename.hasSuffix(".sdkstatcache") else { return nil }
            var s = stat()
            guard lstat(cache.appendingPathComponent(filename).path,&s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
            return Date(timeIntervalSince1970:Double(s.st_mtimespec.tv_sec))
        }
        if let latest = dates.max() {
            let old = Date().timeIntervalSince(latest) > 30 * 86_400
            return .init(risk:.protected,reason:"마지막 SDK 캐시 변경 " + latest.formatted(date:.abbreviated,time:.omitted)
                         + (old ? " · 30일 이상 경과, Xcode에서 사용 여부를 확인하세요." : " · 최근 30일 안에 변경됐습니다."))
        }
        return .init(risk:.protected,reason:"일치하는 SDK 캐시 기록이 없어 마지막 사용 시각을 확인할 수 없습니다.")
    }

    static func marker(for item: CleanupItem) -> Bool {
        let parent = parentDir(item.id)
        guard let project = item.project, DiskIndex.contained(parent, in: project) else { return false }
        func file(_ name: String) -> Bool {
            var s = stat()
            return lstat(joinPath(parent, name), &s) == 0 && s.st_mode & S_IFMT == S_IFREG
        }
        if let output = BuildOutput(item.id) { return output.verifies(item) }
        switch item.category {
        case .swift: return file("Package.swift")
        case .packages, .web: return file("package.json")
        case .rust: return file("Cargo.toml")
        case .gradle: return ["settings.gradle", "build.gradle", "settings.gradle.kts", "build.gradle.kts"].contains(where:file)
        case .build, .derived:
            if ["build.gradle","build.gradle.kts","CMakeLists.txt","Package.swift"].contains(where:file) { return true }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return false }
            return names.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        default: return false
        }
    }

    static func inspect(_ item: CleanupItem, store: DiskIndex, probe: CleanupProbe,
                        devices: [String:SimulatorState] = [:]) throws -> Self {
        try inspect(item,store:store,probe:probe,devices:devices,batch:false)
    }

    static func inspect(_ item: CleanupItem, store: DiskIndex, probe: CleanupProbe,
                        devices: [String:SimulatorState], batch: Bool) throws -> Self {
        func result(_ risk: CleanupRisk, _ reason: String) -> Self {
            Self(assessment: .init(risk:risk, reason:reason))
        }
        try Task.checkCancellation()
        let live = try TrashRequest.validate(item.entry, store:store)
        if probe.isOpen(item.id) { return result(.busy, "현재 사용자의 프로세스가 이 항목을 열고 있습니다.") }
        if item.category == .simulator {
            guard let state = devices[item.id] else { return result(.unknown, "기기 상태를 확인할 수 없습니다. Xcode에서 확인하세요.") }
            return Self(assessment:state.assessment)
        }
        if item.category == .sdk {
            return Self(assessment:sdkActivity(item, cache:FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Developer/Xcode/DerivedData/SDKStatCaches.noindex")))
        }
        guard item.category.buildOutput else {
            return result([.docker, .sdk, .android].contains(item.category) ? .protected : .review, item.category.impact)
        }
        guard item.entry.inode != 0 else { return result(.unknown, "이전 색인의 폴더입니다. 이 항목을 한 번 갱신하세요.") }
        let stamp = Date(timeIntervalSince1970: Double(live.st_mtimespec.tv_sec))
        let first = probe.assess(path:item.id, project:item.project, regenerable:marker(for:item), modified:stamp)
        guard first.risk == .candidate else { return Self(assessment:first, modified:stamp) }
        var automatic = BatchEvidence.verifies(item)
        if batch && !automatic {
            return result(.protected,"재생성에 필요한 파일을 확인할 수 없습니다.")
        }

        // Inspect only the proposed directory. The scanner doesn't follow symbolic links.
        let mounts = StartupScan.exclusions()
        guard !mounts.contains(where: { DiskIndex.contained($0, in:item.id) }) else {
            return result(.protected, "다른 볼륨이 연결된 폴더입니다.")
        }
        var latest = live.st_mtimespec.tv_sec
        var protected = false, tooLarge = false, digest = SHA256()
        var count: Int64 = 0
        let tree = scan([item.id], threads:1, keepEntries:false, skippingDirectories:mounts,
                        readIdentities:true, isCancelled:{ Task.isCancelled || tooLarge || protected }) { directory, files in
            var buffer = Data(directory.utf8)
            for file in files {
                if file.name == ".git" || file.device != live.st_dev { protected = true; return }
                if automatic && BatchEvidence.sensitive(file.name) &&
                    !BatchEvidence.packageConfig(item,directory:directory,file:file) { automatic = false }
                latest = max(latest, Int(file.mtime))
                count += 1
                if count > 500_000 { tooLarge = true; return }
                buffer.append(0)
                buffer.append(contentsOf: file.name.utf8)
                buffer.append(0)
                buffer.append(contentsOf:"\(file.inode)/\(file.size)/\(file.mtime)".utf8)
            }
            digest.update(data:buffer)
        }
        try Task.checkCancellation()
        if tooLarge { return result(.unknown, "50만 파일을 초과해 전체 상태를 검증하지 못했습니다.") }
        guard tree.errors == 0 else { return result(.unknown, "검사할 수 없는 하위 항목이 있습니다.") }
        if protected || tree.dirs.contains(where: { baseName($0) == ".git" }) {
            return result(.protected, "하위 저장소나 다른 볼륨이 들어 있습니다.")
        }
        for i in tree.dirs.indices {
            if automatic && BatchEvidence.sensitive(baseName(tree.dirs[i])) { automatic = false }
            latest = max(latest, Int(tree.dirMtime[i]))
            digest.update(data:Data("\(tree.dirs[i])\u{0}\(tree.dirMtime[i])".utf8))
        }
        guard count == item.files else { return result(.unknown, "색인과 파일 수가 다릅니다. 이 항목을 갱신하세요.") }
        let modified = Date(timeIntervalSince1970: Double(latest))
        if Date().timeIntervalSince(modified) < 86_400 {
            return Self(assessment:.init(risk:.review,reason:"최근 24시간 이내에 변경된 파일이나 폴더가 있습니다."),modified:modified)
        }
        if batch && !automatic { return result(.protected,"별도로 검토할 설정이나 데이터가 있습니다.") }
        let assessment: CleanupAssessment
        if !automatic && item.category == .packages {
            assessment = .init(risk:.candidate,reason:"설치 기록과 잠금 파일이 일치하는지 또는 별도로 보관할 설정과 데이터가 있는지 확인하세요.")
        } else { assessment = first }
        return Self(assessment:assessment, permit: CleanupPermit(item:item, signature:Data(digest.finalize())),
                    modified:modified,batchEligible:automatic)
    }
}
