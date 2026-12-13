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
        case .permission: return "Finder에서 읽기 권한을 확인하세요. 보호된 폴더는 계속 제한될 수 있습니다."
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
        guard let issue = issues.first else { return "폴더를 읽지 못해 색인을 갱신하지 않았습니다." }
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

    var label: String {
        if local > 0 { return "읽지 못한 항목 \(local.formatted())건" }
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
        return Self(local:local, indexed:known, legacy:legacy, checked:checked || legacy == 0)
    }
}

struct ReadProblem: Identifiable {
    let id: Int64
    let issue: ScanIssue
    let retryPath: String?
    var reason: ReadReason { ReadReason(issue.code) }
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
            for (offset,issue) in attempts.enumerated() {
                if cancelled() { throw CancellationError() }
                result.append(ReadProblem(id: -Int64(offset + 1), issue:issue, retryPath:try retryPath(issue)))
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
                result.append(ReadProblem(id:rows.int(0), issue:issue, retryPath:try retryPath(issue)))
            }
            return result
        }
    }
}
