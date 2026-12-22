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
    private(set) var source: (url: URL, scope: String)? = nil
    var groups: [(kind: CleanupKind, bytes: Int64, count: Int)] {
        Dictionary(grouping: items, by: \.category).map { (key, values) in
            (kind: key, bytes: values.reduce(Int64(0)) { $0 + $1.bytes }, count: values.count)
        }.sorted { $0.bytes == $1.bytes ? $0.kind.rawValue < $1.kind.rawValue : $0.bytes > $1.bytes }
    }

    // The catalog contains only outermost matches. A move debits each containing
    // project once, including the parents of a nested Git repository.
    func removing(_ item: CleanupItem, updated: Date = Date()) -> Self {
        guard let current = items.first(where: { $0.id == item.id }),
              current.entry.device == item.entry.device, current.entry.inode == item.entry.inode,
              current.entry.kind == item.entry.kind else { return self }
        let remaining = items.filter { !DiskIndex.contained($0.id, in: current.id) }
        let removedBytes = max(0, current.bytes)
        let adjusted = projects.compactMap { project -> CleanupProject? in
            guard !DiskIndex.contained(project.path, in: current.id) else { return nil }
            guard DiskIndex.contained(current.id, in: project.path) else { return project }
            return CleanupProject(path:project.path, linked:project.linked,
                                  bytes:project.bytes > removedBytes ? project.bytes - removedBytes : 0,
                                  activity:max(project.activity ?? .distantPast, updated),
                                  repository:project.repository)
        }.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        return Self(items:remaining, projects:adjusted, truncated:truncated, updated:updated, source:source)
    }

    // Cleanup proposals consist of distinct, outermost catalog rows. Debit
    // each project ancestor once per successful move, then sort only once.
    func removingBatch(_ removed: [CleanupItem], updated: Date = Date()) -> Self {
        let paths = Set(removed.map(\.id))
        guard !paths.isEmpty else { return self }
        let roots = Set(projects.map(\.path))
        var debits = [String:Int64]()
        let remaining = items.filter { item in
            guard paths.contains(item.id) else { return true }
            var path = parentDir(item.id)
            while path != "/" {
                if roots.contains(path) { debits[path,default:0] += item.bytes }
                path = parentDir(path)
            }
            return false
        }
        let adjusted = projects.map { project -> CleanupProject in
            guard let debit = debits[project.path] else { return project }
            return CleanupProject(path:project.path,linked:project.linked,bytes:max(0,project.bytes - debit),
                                  activity:max(project.activity ?? .distantPast,updated),repository:project.repository)
        }.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        return Self(items:remaining,projects:adjusted,truncated:truncated,updated:updated,source:source)
    }

    // Only patch a recognized build folder after an exact scoped refresh.
    // A different identity for this folder is valid, but its old review is not.
    // Return nil if the caller needs to rebuild the classification instead.
    func refreshing(_ item: CleanupItem, in store: DiskIndex) throws -> Self? {
        guard let source, source.url == store.url, DiskIndex.contained(item.id, in:source.scope),
              !truncated, item.category.buildOutput, item.entry.kind == kindDir,
              let position = items.firstIndex(where: { $0.id == item.id }),
              items[position].project == item.project, items[position].category == item.category,
              items[position].entry.inode == item.entry.inode,
              items[position].entry.device == item.entry.device else { return nil }
        let db = try Database(store.url, write:false)
        return try db.transaction(write:false) {
            let state = try Statement(db,"SELECT updated,path,scope FROM state,map_info LIMIT 1")
            guard try state.next(), state.text(1) == store.root, state.text(2) == item.id,
                  var id = try store.node(item.id,in:db) else { return nil }
            let date = Date(timeIntervalSince1970:Double(state.int(0)))
            let row = try Statement(db, """
                SELECT parent,kind,bytes,files,dev,ino,
                       (SELECT kind FROM node g WHERE g.parent=n.id AND g.name='.git')
                FROM node n WHERE id=?
                """)
            var path = item.id, nearest: String?
            var totals = [String:(Int64,Date?)]()
            let activity = try Statement(db,"SELECT modified FROM project_activity WHERE path=?")
            let knownProjects = Set(projects.map(\.path))
            var replacements = items
            while DiskIndex.contained(path,in:store.root) {
                try Task.checkCancellation()
                row.reset(); row.bind(1,id)
                guard try row.next(), row.int(1) == Int64(kindDir) else { return nil }
                let marker = row.int(6) == Int64(kindDir) || row.int(6) == Int64(kindFile)
                // Refreshing only the item cannot add a new .git marker in its
                // parent to SQLite. Do not reuse a relationship that changed.
                var info = stat()
                if lstat(joinPath(path,".git"),&info) == 0 {
                    let kind = info.st_mode & S_IFMT
                    guard (kind == S_IFDIR && row.int(6) == Int64(kindDir)) ||
                          (kind == S_IFREG && row.int(6) == Int64(kindFile)) else { return nil }
                } else if errno != ENOENT || marker { return nil }
                let bytes = row.int(2)
                if path == item.id {
                    guard !marker, bytes > 0, Self.category(path,folder:true,bytes:bytes) == item.category else { return nil }
                    let entry = MapEntry(name:baseName(path),path:path,kind:kindDir,bytes:bytes,
                                         device:row.int(4),inode:row.int(5))
                    replacements[position] = CleanupItem(entry:entry,category:item.category,project:item.project,files:row.int(3))
                } else {
                    if DiskIndex.contained(path,in:source.scope), knownProjects.contains(path) != marker { return nil }
                    if marker {
                        if nearest == nil { nearest = path }
                        activity.reset(); try activity.bind(1,path)
                        let stamp = try activity.next() ? Date(timeIntervalSince1970:Double(activity.int(0))) : nil
                        totals[path] = (bytes,stamp)
                    }
                }
                if path == store.root { break }
                path = parentDir(path)
                id = row.int(0)
            }
            guard id == 1, nearest == item.project else { return nil }
            let adjusted = projects.map { project -> CleanupProject in
                guard let (bytes,stamp) = totals[project.path] else { return project }
                let latest = stamp.map { max(project.activity ?? .distantPast, $0) } ?? project.activity
                return CleanupProject(path:project.path,linked:project.linked,bytes:bytes,
                                      activity:latest,repository:project.repository)
            }
            return Self(items:replacements.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes },
                        projects:adjusted.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes },
                        truncated:truncated, updated:date, source:source)
        }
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
        if let output = BuildOutput(path) { return output.category }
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
        // An unresolved marker cannot be used to reuse a worktree's approval.
        return CleanupAccess.shared.read(path) { readRepositoryKey(path,marker:marker) } ?? marker
    }

    private static func readRepositoryKey(_ path: String, marker: String) -> String {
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
            guard let scopeID = try store.node(scope, in: db) else { throw IndexUnavailable() }
            let state = try Statement(db, "SELECT updated FROM state")
            guard try state.next() else { throw IndexUnavailable() }
            let date = Date(timeIntervalSince1970: Double(state.int(0)))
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
            // The parent/name index can fetch small subtrees without reading every
            // row on the volume. Keep the sequential pass for large scopes.
            let size = try Statement(db, "SELECT files+folders, (SELECT files+folders FROM node WHERE id=1) FROM node WHERE id=?")
            size.bind(1,scopeID)
            guard try size.next() else { throw IndexUnavailable() }
            let scoped = scopeID != 1 && size.int(0) <= 50_000 && size.int(0) <= size.int(1) / 8
            let source = scoped ? """
                (
                    WITH RECURSIVE
                    branch(id) AS (
                        SELECT ?3 UNION
                        SELECT n.id FROM branch b JOIN node n ON n.parent=b.id WHERE n.kind=?1
                    ),
                    ancestors(id) AS (
                        SELECT parent FROM node WHERE id=?3 UNION
                        SELECT n.parent FROM ancestors a JOIN node n ON n.id=a.id WHERE n.parent>0
                    )
                    SELECT n.* FROM branch b JOIN node n ON n.parent=b.id
                    UNION ALL SELECT * FROM node WHERE id=?3
                    UNION ALL SELECT n.* FROM ancestors a JOIN node n ON n.parent=a.id
                        WHERE n.name='.git' AND n.id!=?3
                )
                """ : "node"
            let sql = """
                SELECT parent,name,kind,bytes,files,dev,ino FROM \(source)
                WHERE (kind=?1 AND bytes>0 AND
                    (name IN ('node_modules','.build','build','target','.next','DerivedData','.gradle',
                     'out','arm64-apple-macosx','x86_64-apple-macosx','Intermediates.noindex',
                     'iOS DeviceSupport','watchOS DeviceSupport','tvOS DeviceSupport','avd','platforms',
                     'system-images','ndk','build-tools','.colima','com.docker.docker','group.com.docker',
                     'ms-playwright','ms-playwright-mcp') OR name GLOB '*.sdk' OR name GLOB 'AndroidStudio*'
                     OR (length(name)=36 AND name GLOB '????????-????-????-????-????????????')
                     OR bytes>=100000000))
                   OR (kind=?2 AND bytes>=10000000) OR name='.git'
                """
            let matches = try Statement(db, sql)
            matches.bind(1, Int64(kindDir)); matches.bind(2, Int64(kindFile))
            if scoped { matches.bind(3,scopeID) }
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
            // Replace a broad match with output rows. Keep the parent in
            // accepted so checkouts and other siblings cannot enter the plan.
            var outputs = [String:[(MapEntry,CleanupKind,Int64)]]()
            for hit in hits {
                guard let output = BuildOutput(hit.0.path) else { continue }
                let parent = parentDir(hit.0.path)
                if output == .xcode {
                    if let container = ancestor(parent, matches:{ ["build","DerivedData"].contains(baseName($0)) }) {
                        outputs[container,default:[]].append(hit)
                    }
                } else { outputs[parent,default:[]].append(hit) }
            }
            for (entry, type, files) in hits.sorted(by: { $0.0.path.utf8.count < $1.0.path.utf8.count }) {
                if cancelled() { throw CancellationError() }
                guard ancestor(entry.path, matches: accepted.contains) == nil,
                      !entry.path.contains("/.git/"), !entry.path.contains("/.Trash/") else { continue }
                accepted.insert(entry.path)
                for (child, category, count) in outputs[entry.path] ?? [(entry,type,files)] {
                    let project = ancestor(parentDir(child.path)) { roots[$0] != nil }
                    items.append(CleanupItem(entry:child, category:category, project:project, files:count))
                }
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
                        truncated:truncated, updated:date, source:(store.url,scope))
        }
    }
}
