import Darwin
import Foundation
import FSQScan

enum CleanupKind: String, CaseIterable, Identifiable {
    case swift = "Swift 빌드"
    case build = "빌드 결과물"
    case packages = "Node.js 의존성"
    case rust = "Rust 빌드"
    case web = "Next.js 빌드"
    case derived = "Xcode DerivedData"
    case gradle = "Gradle"
    case simulator = "시뮬레이터"
    case sdk = "SDK 및 기기 지원"
    case android = "Android Studio 및 에뮬레이터"
    case docker = "Docker 및 Colima"
    case recording = "임시 녹화 및 미디어"
    case temporary = "대용량 임시 파일"
    case browser = "브라우저 테스트 도구"
    case cache = "앱 캐시"

    var id: Self { self }
    var icon: String {
        switch self {
        case .simulator, .android: return "iphone"
        case .sdk, .derived: return "hammer"
        case .recording, .temporary: return "film"
        case .docker: return "shippingbox"
        case .browser, .cache: return "externaldrive"
        default: return "chevron.left.forwardslash.chevron.right"
        }
    }
    var buildOutput: Bool {
        [.swift, .build, .packages, .rust, .web, .derived, .gradle].contains(self)
    }
    var impact: String {
        switch self {
        case .packages, .gradle: return "의존성 재설치와 네트워크가 필요할 수 있습니다."
        case .derived, .build, .rust, .swift, .web: return "다음 실행 시 다시 빌드해야 할 수 있습니다."
        case .simulator, .android: return "기기 상태와 앱 데이터가 포함될 수 있습니다. 개발 도구에서 검토하세요."
        case .sdk: return "플랫폼 도구와 지원 파일입니다. 마지막 실행 시각만으로 사용 여부를 알 수 없습니다."
        case .docker: return "디스크 이미지에 데이터베이스와 볼륨이 포함될 수 있습니다."
        case .temporary, .recording: return "원본 녹화 또는 작업 중인 임시 파일일 수 있습니다."
        case .browser: return "다시 내려받아야 하거나 실행 중인 브라우저가 사용할 수 있습니다."
        case .cache: return "앱에서 사용 여부를 확인하세요. 오프라인 데이터가 포함될 수 있습니다."
        }
    }
}

struct CleanupItem: Identifiable {
    let entry: MapEntry
    let category: CleanupKind
    let project: String?
    let files: Int64
    var id: String { entry.path }
    var bytes: Int64 { entry.bytes }
    var cost: String {
        guard category.buildOutput else { return "직접 확인" }
        if bytes >= 1_000_000_000 || files >= 20_000 { return "높음" }
        if bytes >= 100_000_000 || files >= 1_000 || category == .packages { return "보통" }
        return "낮음"
    }
}

struct CleanupProject: Identifiable {
    let path: String
    let linked: Bool
    let bytes: Int64
    let activity: Date?
    let repository: String
    var id: String { path }
}

struct CleanupCatalog {
    let items: [CleanupItem]
    let projects: [CleanupProject]
    let truncated: Bool
    let updated: Date
    let errors: Int
    var groups: [(kind: CleanupKind, bytes: Int64, count: Int)] {
        Dictionary(grouping: items, by: \.category).map { (key, values) in
            (kind: key, bytes: values.reduce(Int64(0)) { $0 + $1.bytes }, count: values.count)
        }.sorted { $0.bytes == $1.bytes ? $0.kind.rawValue < $1.kind.rawValue : $0.bytes > $1.bytes }
    }

    static func category(_ path: String, folder: Bool, bytes: Int64) -> CleanupKind? {
        let name = baseName(path), parent = parentDir(path)
        if !folder {
            guard bytes >= 10_000_000, path.hasPrefix("/private/tmp/") || path.hasPrefix("/tmp/") ||
                path.hasPrefix("/private/var/folders/") || path.contains("/Library/Caches/") else { return nil }
            if [".mov", ".mp4", ".m4v", ".webm"].contains(where: { name.lowercased().contains($0) }) { return .recording }
            return bytes >= 100_000_000 ? .temporary : nil
        }
        if parent.hasSuffix("/CoreSimulator/Devices"), UUID(uuidString: name) != nil { return .simulator }
        if name.hasSuffix(".sdk"), parent.hasSuffix("/SDKs") { return .sdk }
        if parent.hasSuffix("/Android/sdk"), ["platforms","system-images","ndk","build-tools"].contains(name) { return .sdk }
        if parent.hasSuffix("/Library/Caches/Google"), name.hasPrefix("AndroidStudio") { return .android }
        if parent.hasSuffix("/Library/Caches") {
            if name.hasPrefix("ms-playwright") { return .browser }
            if bytes >= 100_000_000, !name.hasPrefix("com.ga-ut.fsq"), name != "Google" { return .cache }
        }
        switch name {
        case "node_modules": return .packages
        case "target": return .rust
        case ".build": return .swift
        case "build": return .build
        case ".next": return .web
        case "DerivedData": return .derived
        case ".gradle": return .gradle
        case "avd" where parent.hasSuffix("/.android"): return .android
        case "iOS DeviceSupport", "watchOS DeviceSupport", "tvOS DeviceSupport": return .sdk
        case ".colima", "com.docker.docker", "group.com.docker": return .docker
        default: return nil
        }
    }

    // A linked worktree's .git file points to its administrative directory.
    // Read only the small, local marker, never repository configuration or hooks.
    static func repositoryKey(_ path: String, linked: Bool) -> String {
        let marker = joinPath(path, ".git")
        guard linked else { return marker }
        let fd = open(marker, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return marker }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, (1...4096).contains(info.st_size) else { return marker }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        guard read(fd, &buffer, buffer.count) == buffer.count,
              let value = String(bytes: buffer, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              value.hasPrefix("gitdir: "), value.count > 8 else { return marker }
        let valuePath = String(value.dropFirst(8))
        let absolute = valuePath.hasPrefix("/") ? valuePath : joinPath(path, valuePath)
        let admin = (absolute as NSString).standardizingPath
        guard parentDir(admin).hasSuffix("/worktrees") else { return marker }
        return parentDir(parentDir(admin))
    }

    // Reuse the stored tree. Only matching nodes and their ancestors need paths.
    static func load(_ store: DiskIndex, scope: String,
                     cancelled: @escaping () -> Bool = { false }) throws -> Self {
        guard !cancelled(), DiskIndex.contained(scope, in: store.root) else { throw CancellationError() }
        let db = try Database(store.url, write: false)
        let watcher = DatabaseCancellation(db, cancelled)
        defer { watcher.stop() }
        return try db.transaction(write: false) {
            guard try store.node(scope, in: db) != nil else { throw IndexUnavailable() }
            let state = try Statement(db, "SELECT updated,errors FROM state")
            guard try state.next() else { throw IndexUnavailable() }
            let date = Date(timeIntervalSince1970: Double(state.int(0)))
            let errors = Int(state.int(1))
            let parent = try Statement(db, "SELECT parent,name,bytes FROM node WHERE id=?")
            var paths = [Int64:(String,Int64)]()
            func locate(_ id: Int64, depth: Int = 0) throws -> (String,Int64) {
                if let value = paths[id] { return value }
                guard id > 0, depth < 512 else { throw IndexUnavailable() }
                parent.reset(); parent.bind(1,id)
                guard try parent.next() else { throw IndexUnavailable() }
                let up = parent.int(0), name = parent.text(1), bytes = parent.int(2)
                guard id == 1 || valid(name) else { throw IndexUnavailable() }
                let value = (id == 1 ? store.root : joinPath(try locate(up, depth: depth+1).0, name), bytes)
                if paths.count < 100_000 { paths[id] = value }
                return value
            }
            func valid(_ name: String) -> Bool {
                !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            }
            let sql = """
                SELECT parent,name,kind,bytes,files,dev,ino FROM node
                WHERE (kind=? AND bytes>0 AND
                    (name IN ('node_modules','.build','build','target','.next','DerivedData','.gradle',
                     'iOS DeviceSupport','watchOS DeviceSupport','tvOS DeviceSupport','avd','platforms',
                     'system-images','ndk','build-tools','.colima','com.docker.docker','group.com.docker',
                     'ms-playwright','ms-playwright-mcp') OR name GLOB '*.sdk' OR name GLOB 'AndroidStudio*'
                     OR (length(name)=36 AND name GLOB '????????-????-????-????-????????????')
                     OR bytes>=100000000))
                   OR (kind=? AND bytes>=10000000) OR name='.git'
                """
            let matches = try Statement(db, sql)
            matches.bind(1, Int64(kindDir)); matches.bind(2, Int64(kindFile))
            var hits = [(MapEntry, CleanupKind, Int64)]()
            var roots = [String:(Bool,Int64)]()
            var truncated = false
            while try matches.next() {
                if cancelled() { throw CancellationError() }
                let name = matches.text(1)
                guard valid(name), matches.int(0) > 0 else { continue }
                let (dir, size) = try locate(matches.int(0))
                let path = joinPath(dir, name)
                let kind = UInt8(clamping: matches.int(2)), bytes = matches.int(3)
                if name == ".git", kind == kindFile || kind == kindDir {
                    if DiskIndex.contained(dir, in: scope) || DiskIndex.contained(scope, in: dir) {
                        roots[dir] = (kind == kindFile, size)
                    }
                } else if DiskIndex.contained(path, in: scope),
                          let type = category(path, folder: kind == kindDir, bytes: bytes) {
                    let entry = MapEntry(name:name, path:path, kind:kind, bytes:bytes,
                                         device:matches.int(5), inode:matches.int(6))
                    hits.append((entry, type, matches.int(4)))
                }
                if hits.count + roots.count >= 40_000 { truncated = true; break }
            }
            let hasActivity = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='project_activity'").next()
            let activity = hasActivity ? try Statement(db, "SELECT modified FROM project_activity WHERE path=?") : nil
            // A node_modules folder may contain thousands more by the same name.
            // Attribute each byte once, to its outermost recognized container.
            var accepted = Set<String>(), items = [CleanupItem]()
            func ancestor(_ path: String, matches: (String) -> Bool) -> String? {
                var cursor = path
                while DiskIndex.contained(cursor, in: store.root) {
                    if matches(cursor) { return cursor }
                    if cursor == store.root { break }
                    cursor = parentDir(cursor)
                }
                return nil
            }
            for (entry, type, files) in hits.sorted(by: { $0.0.path.utf8.count < $1.0.path.utf8.count }) {
                if cancelled() { throw CancellationError() }
                guard ancestor(entry.path, matches: accepted.contains) == nil,
                      !entry.path.contains("/.git/"), !entry.path.contains("/.Trash/") else { continue }
                accepted.insert(entry.path)
                let project = ancestor(parentDir(entry.path)) { roots[$0] != nil }
                items.append(CleanupItem(entry:entry, category:type, project:project, files:files))
            }
            var projects = [CleanupProject]()
            for (path, record) in roots {
                guard !cancelled() else { throw CancellationError() }
                guard DiskIndex.contained(path, in: scope),
                      ancestor(path, matches: accepted.contains) == nil, !path.contains("/.git/"),
                      !path.contains("/.Trash/") else { continue }
                if projects.count >= 2_000 { truncated = true; break }
                var info = stat()
                let live = lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                var stamp = live ? Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)) : nil
                if let activity {
                    activity.reset(); try activity.bind(1,path)
                    if try activity.next() { stamp = max(stamp ?? .distantPast, Date(timeIntervalSince1970: Double(activity.int(0)))) }
                }
                if live {
                    for leaf in [".git", ".git/index", ".git/HEAD"] {
                        if lstat(joinPath(path,leaf), &info) == 0 {
                            stamp = max(stamp ?? .distantPast, Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)))
                            if info.st_mode & S_IFMT != S_IFDIR && leaf == ".git" { break }
                        }
                    }
                }
                let marker = joinPath(path,".git")
                let key = live ? repositoryKey(path, linked:record.0) : marker
                projects.append(CleanupProject(path:path, linked:record.0 && key != marker, bytes:record.1, activity:stamp, repository:key))
            }
            return Self(items:items.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes },
                        projects:projects.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes },
                        truncated:truncated, updated:date, errors:errors)
        }
    }
}
