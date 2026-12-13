import Darwin
import Foundation
import FSQScan

enum ReadReason: String, CaseIterable, Identifiable {
    case permission = "접근 제한"
    case changed = "이동 또는 변경"
    case temporary = "일시적 문제"
    case io = "읽기 실패"
    case invalid = "경로 확인 필요"
    case unknown = "원인 미기록"

    var id: Self { self }

    init(_ code: Int32) {
        switch code {
        case EPERM, EACCES: self = .permission
        case ENOENT, ENOTDIR, ESTALE: self = .changed
        case EAGAIN, EINTR, EBUSY, EMFILE, ENFILE, ETIMEDOUT, ENOMEM: self = .temporary
        case ELOOP, ENAMETOOLONG, EILSEQ, EINVAL: self = .invalid
        case 0: self = .unknown
        default: self = .io
        }
    }

    var advice: String {
        switch self {
        case .permission: return "macOS가 읽기를 제한했습니다. 시스템 관리 위치는 정상적인 제한일 수 있습니다."
        case .changed: return "스캔 중 경로가 사라지거나 변경됐습니다. 이동이 끝나면 다시 확인하세요."
        case .temporary: return "사용 중인 작업이 끝나거나 시스템 부하가 줄어들면 다시 확인하세요."
        case .io: return "디스크 연결과 파일 상태를 확인하세요. 반복되면 중요한 파일을 먼저 백업하세요."
        case .invalid: return "이름이나 링크 경로를 확인한 뒤 지도에서 상위 폴더를 갱신하세요."
        case .unknown: return "이전 색인에 원인 정보가 없습니다. 해당 위치를 다시 확인하세요."
        }
    }
}

struct ReadFailure: LocalizedError {
    let scope: String
    let issues: [ScanIssue]

    var errorDescription: String? {
        guard let issue = issues.first(where: { ReadReason($0.code) == .io }) ?? issues.first else { return "폴더를 읽지 못해 색인을 갱신하지 않았습니다." }
        let reason = ReadReason(issue.code)
        return "\(reason.rawValue) · \(issues.count.formatted())건\n\(issue.path)\n\n\(reason.advice)\n기존 색인은 변경하지 않았습니다."
    }
}

// A rejected partial refresh must not change the committed map or its coverage.
// Keep the most recent failed attempt separately for the lifetime of the open map.
struct ReadAttempts {
    private(set) var issues: [ScanIssue] = []
    mutating func record(_ error: Error, scope: String) {
        guard let failure = error as? ReadFailure, failure.scope == scope else { return }
        issues = failure.issues
    }
    mutating func clear(scope: String) {
        issues.removeAll { DiskIndex.contained($0.path, in: scope) }
    }
}

struct ReadHealth {
    let local: Int
    let indexed: Int
    let legacy: Int
    let checked: Bool
    let retained: Int
    let denied: Int
    let ioFailures: Int
    let permissions: Int

    var label: String {
        if ioFailures > 0 { return "읽기 실패 \(ioFailures.formatted())건" }
        if retained > 0 { return "이전 색인 보존 \(retained.formatted())곳" }
        if local > 0, permissions == local { return "접근 제한 \(permissions.formatted())건" }
        if local > 0 { return "미확인 \(local.formatted())건" }
        if !checked { return "이 폴더 기록 불충분" }
        return "이 폴더 읽기 완료"
    }

    static func load(_ db: Database, scope: String, total: Int, legacy: Int, checked: Bool) throws -> Self {
        let known = max(0, total - legacy)
        var local = 0
        if known > 0 {
            let query = try Statement(db, "SELECT count(*) FROM read_errors WHERE path=? OR (path>=? AND path<?)")
            try query.bind(1, scope)
            try query.bind(2, scope == "/" ? "/" : scope + "/")
            try query.bind(3, scope == "/" ? "0" : scope + "0")
            if try query.next() { local = Int(query.int(0)) }
        }
        let retained = try count(db, table:"retained_paths", scope:scope)
        let denied = try count(db, table:"denied_paths", scope:scope)
        var ioFailures = 0, permissions = 0
        if local > 0, try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='read_issue_codes'").next() {
            let q = try Statement(db, """
                SELECT c.code,count(*) FROM read_errors r JOIN read_issue_codes c
                  ON c.issue_id=r.rowid AND c.path=r.path
                WHERE r.path=? OR (r.path>=? AND r.path<?) GROUP BY c.code
                """)
            try q.bind(1,scope); try q.bind(2,scope == "/" ? "/" : scope + "/")
            try q.bind(3,scope == "/" ? "0" : scope + "0")
            while try q.next() {
                switch ReadReason(Int32(clamping:q.int(0))) {
                case .io: ioFailures += Int(q.int(1))
                case .permission: permissions += Int(q.int(1))
                default: break
                }
            }
        }
        return Self(local:local, indexed:known, legacy:legacy, checked:checked || legacy == 0,
                    retained:retained, denied:denied, ioFailures:ioFailures, permissions:permissions)
    }

    private static func count(_ db: Database, table: String, scope: String) throws -> Int {
        guard ["retained_paths", "denied_paths"].contains(table),
              try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='\(table)'").next()
        else { return 0 }
        let extra = table == "denied_paths" ? " AND attempts>=2" : ""
        let query = try Statement(db, "SELECT count(*) FROM \(table) WHERE (path=? OR (path>=? AND path<?))\(extra)")
        try query.bind(1, scope); try query.bind(2, scope == "/" ? "/" : scope + "/")
        try query.bind(3, scope == "/" ? "0" : scope + "0")
        var result = try query.next() ? Int(query.int(0)) : 0
        if table == "retained_paths" {
            let ancestor = try Statement(db,"SELECT 1 FROM retained_paths WHERE path=?")
            var cursor = scope
            while cursor != "/" {
                cursor = parentDir(cursor)
                ancestor.reset(); try ancestor.bind(1,cursor)
                if try ancestor.next() { result += 1; break }
            }
        }
        return result
    }
}

enum ReadProblemSource: Equatable { case current, retained, legacyUnknown }

struct ReadProblem: Identifiable {
    let id: Int64
    let issue: ScanIssue
    let retryPath: String?
    let source: ReadProblemSource
    let checkedAt: Date?
    let denialAttempts: Int
    var reason: ReadReason { ReadReason(issue.code) }
    var systemManaged: Bool { Self.managed(issue) }

    static func managed(_ issue: ScanIssue) -> Bool {
        guard ReadReason(issue.code) == .permission else { return false }
        return ["/System", "/Library/Apple", "/Library/Application Support/Apple", "/private/var/db"]
            .contains { DiskIndex.contained(issue.path,in:$0) }
    }
}

// Preserve the one-column read_errors table so earlier versions can still use
// this index. The trigger also removes details on refresh by an older writer.
enum ReadIssueStore {
    static func install(_ db: Database) throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS read_issue_codes(
                issue_id INTEGER PRIMARY KEY, path TEXT NOT NULL, code INTEGER NOT NULL);
            CREATE TRIGGER IF NOT EXISTS clear_read_issue_code AFTER DELETE ON read_errors
            BEGIN DELETE FROM read_issue_codes WHERE issue_id=OLD.rowid; END;
            """)
    }

    static func insert(_ issues: [ScanIssue], in db: Database) throws {
        guard !issues.isEmpty else { return }
        let failed = try Statement(db, "INSERT INTO read_errors(path) VALUES(?)")
        let code = try Statement(db, "INSERT OR REPLACE INTO read_issue_codes VALUES(last_insert_rowid(),?,?)")
        for issue in issues {
            try failed.bind(1, issue.path); try failed.run()
            try code.bind(1, issue.path); code.bind(2, Int64(issue.code)); try code.run()
        }
    }

    static func problems(_ store: DiskIndex, attempts: [ScanIssue] = [],
                         cancelled: @escaping () -> Bool = { false }) throws -> [ReadProblem] {
        guard !cancelled() else { throw CancellationError() }
        let db = try Database(store.url, write:false)
        let watcher = DatabaseCancellation(db, cancelled)
        defer { watcher.stop() }
        return try db.transaction(write:false) {
            var result = [ReadProblem]()
            let lookup = try Statement(db, "SELECT id,kind FROM node WHERE parent=? AND name=?")
            var parents: [String:Int64] = [store.root:1]
            func retryPath(_ issue: ScanIssue) throws -> String? {
                let path = issue.path
                guard ReadReason(issue.code) != .invalid, path != store.root,
                      DiskIndex.contained(path, in:store.root), !path.utf8.contains(0),
                      !path.contains("//"), !path.hasSuffix("/") else { return nil }
                let parts = path.dropFirst(store.root.count).split(separator:"/")
                guard !parts.contains("."), !parts.contains("..") else { return nil }
                // If an ancestor is missing from the old map, offer only the
                // nearest refreshable branch and show its exact scope in the UI.
                var folder = store.root, id: Int64 = 1
                for part in parts.dropLast() {
                    let name = String(part)
                    folder = joinPath(folder, name)
                    if let cached = parents[folder] { id = cached; continue }
                    lookup.reset(); lookup.bind(1, id); try lookup.bind(2, name)
                    guard try lookup.next(), lookup.int(1) == Int64(kindDir) else { return folder }
                    id = lookup.int(0); parents[folder] = id
                }
                return path
            }
            func metadata(_ table: String, _ column: String) throws -> [String:Int64] {
                guard try Statement(db,"SELECT 1 FROM sqlite_master WHERE type='table' AND name='\(table)'").next() else { return [:] }
                let rows = try Statement(db,"SELECT path,\(column) FROM \(table)")
                var result = [String:Int64]()
                while try rows.next() { result[rows.text(0)] = rows.int(1) }
                return result
            }
            let denials = try metadata("denied_paths","attempts")
            let retained = try metadata("retained_paths","checked_ms")
            for (offset,issue) in attempts.enumerated() {
                if cancelled() { throw CancellationError() }
                let target = ReadReason(issue.code) == .unknown ? nil : try retryPath(issue)
                let suppressed = ReadProblem.managed(issue)
                let path = suppressed ? nil : target
                result.append(ReadProblem(id: -Int64(offset + 1), issue:issue, retryPath:path, source:.current,
                                          checkedAt:nil, denialAttempts:Int(denials[issue.path] ?? 0)))
            }
            guard try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='read_errors'").next()
            else { return result }
            let named = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='read_issue_codes'").next()
            let rows = try Statement(db, named ? """
                SELECT r.rowid,r.path,COALESCE(d.code,0) FROM read_errors r
                LEFT JOIN read_issue_codes d ON d.issue_id=r.rowid AND d.path=r.path ORDER BY r.path
                """ : "SELECT rowid,path,0 FROM read_errors ORDER BY path")
            while try rows.next() {
                if cancelled() { throw CancellationError() }
                let issue = ScanIssue(path:rows.text(1), code:Int32(clamping:rows.int(2)))
                let held = retained[issue.path]
                let origin: ReadProblemSource = held != nil ? .retained : issue.code == 0 ? .legacyUnknown : .current
                let suppressed = ReadProblem.managed(issue)
                let target = suppressed ? nil : try retryPath(issue)
                let checkedAt = held.flatMap { $0 > 0 ? Date(timeIntervalSince1970:Double($0) / 1000) : nil }
                result.append(ReadProblem(id:rows.int(0), issue:issue, retryPath:target, source:origin,
                                          checkedAt:checkedAt, denialAttempts:Int(denials[issue.path] ?? 0)))
            }
            return result
        }
    }
}
