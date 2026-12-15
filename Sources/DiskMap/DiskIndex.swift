import CryptoKit
import Darwin
import Foundation
import FSQScan
import SQLite3

struct IndexUnavailable: LocalizedError {
    var errorDescription: String? { "저장된 색인을 사용할 수 없습니다. 전체 색인을 다시 만들어 주세요." }
    init() {}
}

struct DiskIndex {
    static let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.ga-ut.fsq.diskmap", isDirectory: true)
    let root: String
    let directory: URL
    let url: URL
    private let rootDevice: dev_t
    private let rootInode: ino_t

    init(root folder: URL, directory: URL = cacheDirectory) throws {
        root = folder.standardizedFileURL.resolvingSymlinksInPath().path
        var st = stat()
        guard lstat(root, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw IndexError("선택한 폴더를 열 수 없습니다.")
        }
        rootDevice = st.st_dev; rootInode = st.st_ino
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        let volume = try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let key = "\(root)\u{0}\(volume ?? ""):\(st.st_dev):\(st.st_ino)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        url = self.directory.appendingPathComponent(hash + ".sqlite")
    }

    static func contained(_ path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    func hasMap() throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            let db = try Database(url, write: false)
            try validateState(db)
            return true
        } catch { return false }
    }

    func hasDirectory(_ path: String) throws -> Bool {
        let db = try Database(url, write: false)
        return try db.transaction(write: false) {
            guard let id = try node(path, in: db) else { return false }
            let row = try Statement(db, "SELECT kind FROM node WHERE id=?")
            row.bind(1, id)
            return try row.next() && row.int(0) == Int64(kindDir)
        }
    }

    // Callers supply a normalized path from an indexed page.
    func node(_ path: String, in db: Database) throws -> Int64? {
        guard Self.contained(path, in: root) else { return nil }
        let lookup = try Statement(db, "SELECT id FROM node WHERE parent=? AND name=?")
        let rootRow = try Statement(db, "SELECT id FROM node WHERE id=1 AND parent=0 AND name='' AND kind=?")
        rootRow.bind(1, Int64(kindDir))
        guard try rootRow.next() else { return nil }
        var id = rootRow.int(0)
        for component in path.dropFirst(root.count).split(separator: "/") {
            lookup.reset(); lookup.bind(1, id); try lookup.bind(2, String(component))
            guard try lookup.next() else { return nil }
            id = lookup.int(0)
        }
        return id
    }

    private func validateState(_ db: Database) throws {
        do {
            let state = try Statement(db, "SELECT updated,errors FROM state LIMIT 1")
            guard try state.next() else { throw IndexUnavailable() }
            let index = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='index' AND name='by_name'")
            guard try index.next() else { throw IndexUnavailable() }
            let roots = try Statement(db, "SELECT id FROM node WHERE id=1 AND parent=0 AND name='' AND kind=?")
            roots.bind(1, Int64(kindDir))
            guard try roots.next() else { throw IndexUnavailable() }
        } catch is IndexUnavailable { throw IndexUnavailable() }
        catch { throw IndexUnavailable() }
    }

    /// Apply only successful, already completed cleanups. This updates the
    /// cached tree in a single transaction and never moves a filesystem entry.
    func applyCleanupMoves(_ items: [CleanupItem]) throws {
        guard let first = items.first else { return }
        let stale = IndexError("정리한 경로가 변경되어 기존 색인을 유지했습니다. 상위 폴더를 갱신하세요.")
        guard FileManager.default.fileExists(atPath:url.path) else { throw IndexUnavailable() }
        let db = try Database(url,write:true)
        try db.exec("PRAGMA journal_mode=WAL; PRAGMA cache_size=-32768")
        try db.transaction(write:true) {
            try validateState(db)
            var info = stat()
            guard lstat(root,&info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_dev == rootDevice, info.st_ino == rootInode else { throw stale }
            let lookup = try Statement(db, "SELECT id,kind,dev,ino,bytes,files FROM node WHERE parent=? AND name=?")
            var parents: [String:Int64] = [root:1]
            var targets = [(id:Int64,parent:Int64)]()
            var removed = [String:Int64]()
            var scope = first.id
            for item in items {
                let path = item.id
                guard path != root, Self.contained(path,in:root), !Self.contained(path,in:directory.path),
                      !Self.contained(directory.path,in:path), !path.utf8.contains(0),
                      !path.contains("//"), !path.hasSuffix("/"), item.entry.kind == kindDir,
                      item.entry.inode != 0, removed[path] == nil else { throw stale }
                var cursor = root, parent: Int64 = 1
                for component in path.dropFirst(root.count).split(separator:"/") {
                    guard component != ".", component != ".." else { throw stale }
                    let name = String(component)
                    cursor = joinPath(cursor,name)
                    if let known = parents[cursor] { parent = known; continue }
                    lookup.reset(); lookup.bind(1,parent); try lookup.bind(2,name)
                    guard try lookup.next(), lookup.int(1) == Int64(kindDir) else { throw stale }
                    if cursor == path {
                        guard lookup.int(2) == item.entry.device, lookup.int(3) == item.entry.inode,
                              lookup.int(4) == item.bytes, lookup.int(5) == item.files,
                              lstat(path,&info) != 0, errno == ENOENT else { throw stale }
                        targets.append((lookup.int(0),parent))
                        removed[path] = item.bytes
                    } else {
                        // Never infer a removal through a renamed or symlinked parent.
                        guard lstat(cursor,&info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                              lookup.int(2) == Int64(info.st_dev), lookup.int(3) == Int64(bitPattern:info.st_ino)
                        else { throw stale }
                        parent = lookup.int(0)
                        parents[cursor] = parent
                    }
                }
                guard removed[path] != nil else { throw stale }
                while !Self.contained(path,in:scope) { scope = parentDir(scope) }
            }
            lookup.reset()
            let history = try MapHistory(db,store:self,scope:scope,old:nil,removals:removed)
            let writer = try IndexWriter(db)
            for target in targets { try writer.remove(target.id,parent:target.parent) }
            try writer.settleLinks(root:root,recheck:true,cancelled:{ false },progress:{ _ in })

            try ReadRetention.install(db)
            try db.exec("CREATE TABLE IF NOT EXISTS project_activity(path TEXT PRIMARY KEY,modified INTEGER NOT NULL)")
            for table in ["retained_paths","denied_paths","project_activity"] {
                let clear = try Statement(db,"DELETE FROM \(table) WHERE path=? OR (path>=? AND path<?)")
                for path in removed.keys {
                    try clear.bind(1,path); try clear.bind(2,path + "/"); try clear.bind(3,path + "0"); try clear.run()
                }
            }
            let stamp = try Statement(db, "UPDATE project_activity SET modified=max(modified,?) WHERE path=?")
            stamp.bind(1,Int64(Date().timeIntervalSince1970))
            for parent in parents.keys { try stamp.bind(2,parent); try stamp.run() }
            let now = Date()
            try history.finish(self,issues:[],now:now)
            if !writer.links.isEmpty { try history.reconcileLinkOwners(self,now:now) }
            // Tree deletion may take time for large dependencies. Do not commit
            // a stale absence if a build recreated the output in the meantime.
            for path in removed.keys {
                guard lstat(path,&info) != 0, errno == ENOENT else { throw stale }
            }
        }
    }

    func refresh(_ path: String, onlyIfMissing: Bool = false, automatic: Bool = false,
                 progress: @escaping (String) -> Void = { _ in },
                 scanProgress: ((IndexProgress) -> Void)? = nil,
                 cancelled: @escaping () -> Bool = { false }) throws {
        var rootInfo = stat()
        guard lstat(root, &rootInfo) == 0, rootInfo.st_dev == rootDevice,
              rootInfo.st_ino == rootInode, rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw IndexError("시작 폴더가 이동되었거나 볼륨이 바뀌었습니다. 폴더를 다시 선택하세요.")
        }
        let fm = FileManager.default
        guard Self.contained(path, in: root), !Self.contained(root, in: directory.path) else {
            throw IndexError("색인 범위 밖의 경로입니다.")
        }
        if path != root && !fm.fileExists(atPath: url.path) { throw IndexUnavailable() }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db: Database
        do { db = try Database(url, write: true) }
        catch { if path != root { throw IndexUnavailable() }; throw error }
        do { try db.exec("PRAGMA journal_mode=WAL; PRAGMA cache_size=-32768") }
        catch { if path != root { throw IndexUnavailable() }; throw error }
        let cancellation = DatabaseCancellation(db, cancelled)
        defer { cancellation.stop() }
        var completed: RefreshProgress?
        var deniedSelection: String?
        defer {
            if let deniedSelection, !cancelled() { try? ReadRetention.noteDenial(db,path:deniedSelection) }
        }
        try db.transaction(write: true) {
            try db.exec("""
            CREATE TABLE IF NOT EXISTS state(updated REAL, errors INTEGER);
            CREATE TABLE IF NOT EXISTS node(
              id INTEGER PRIMARY KEY, parent INTEGER, name TEXT NOT NULL, kind INTEGER NOT NULL,
              bytes INTEGER NOT NULL, files INTEGER NOT NULL, folders INTEGER NOT NULL,
              raw INTEGER NOT NULL, dev INTEGER NOT NULL, ino INTEGER NOT NULL, linked INTEGER NOT NULL);
            """)
            if path == root, onlyIfMissing {
                do { try validateState(db); return } catch is IndexUnavailable { /* rebuild below */ }
            }
            if path != root { try validateState(db) }
            guard !cancelled() else { throw CancellationError() }
            var excluded = root == "/" ? StartupScan.exclusions() : []
            excluded.insert(directory.path)
            if excluded.contains(where: { Self.contained(path, in: $0) }) { throw IndexError("스캔에서 제외된 경로입니다.") }
            let retention = try ReadRetention(db,scope:path,automatic:automatic)
            if automatic, retention.blocked[path] != nil { return }
            // A cached ancestor may since have been replaced by a symlink or moved.
            if path != root {
                var ancestor = parentDir(path)
                while Self.contained(ancestor, in: root) {
                    var s = stat()
                    guard lstat(ancestor, &s) == 0 else {
                        let code = errno
                        if ReadReason(code) == .permission { deniedSelection = ancestor }
                        throw ReadFailure(scope:path, issues:[ScanIssue(path:ancestor, code:code)])
                    }
                    guard s.st_mode & S_IFMT == S_IFDIR else {
                        throw IndexError("상위 폴더가 변경되었습니다. 상위 폴더를 갱신하세요.")
                    }
                    if ancestor == root { break }
                    ancestor = parentDir(ancestor)
                }
            }
            let old = try node(path, in: db)
            // The cached aggregate is O(1) and gives scoped refreshes a useful
            // denominator without walking the existing subtree.
            var cachedEntries: Int64?
            if let old {
                let cached = try Statement(db, "SELECT files+folders FROM node WHERE id=?")
                cached.bind(1, old)
                if try cached.next() { cachedEntries = cached.int(0) }
            }
            let parent = path == root ? 0 : try node(parentDir(path), in: db)
            guard let parent else { throw IndexError("상위 폴더를 먼저 갱신하세요.") }
            if path != root {
                let check = try Statement(db, "SELECT kind FROM node WHERE id=?")
                check.bind(1, parent)
                guard try check.next(), check.int(0) == Int64(kindDir) else { throw IndexUnavailable() }
            }
            var st = stat()
            let exists = lstat(path, &st) == 0
            if !exists {
                let code = errno
                if code != ENOENT || path == root {
                    if ReadReason(code) == .permission { deniedSelection = path }
                    throw ReadFailure(scope:path, issues:[ScanIssue(path:path, code:code)])
                }
            }
            // With just one direct child the cached root can be reconstructed
            // from that child, with no traversal of unrelated filesystem paths.
            var onlyChild = false
            if parent == 1, let old, (cachedEntries ?? 0) >= 4096 {
                let sibling = try Statement(db, "SELECT 1 FROM node WHERE parent=1 AND id!=? LIMIT 1")
                sibling.bind(1, old)
                onlyChild = try !sibling.next()
            }
            let bulk = path == root || onlyChild
            let timing = try RefreshProgress(db, bulk: bulk, oldCount: cachedEntries.map(Int.init), scope:path, report: scanProgress)
            var tree: ScanResult?
            if exists && st.st_mode & S_IFMT == S_IFDIR {
                let baseline = cachedEntries.map(Int.init) ?? (path == "/" ? Self.approximateRootEntries() : nil)
                var projection = FrontierEstimate()
                let scanResult = scan([path], threads:automatic ? 2 : 8, skippingDirectories: excluded,
                                      blockedDirectories:retention.blocked, entryLimit:automatic ? AutoRefreshQueue.entryLimit : nil,
                                      onProgress: { progress("항목 " + $0.formatted() + "개 확인") },
                                      onScanProgress: { update in
                    guard !cancelled() else { return }
                    let projected = projection.update(processed: update.entries + 1,
                                                      total: update.estimatedEntries.map { $0 + 1 },
                                                      elapsed: update.elapsed)
                    timing.scanning(processed: update.entries + 1, baseline: baseline,
                                            frontier: projected,
                                            pending: update.pendingDirectories, elapsed: update.elapsed)
                }, readLinkCounts: true, readIdentities: true, isCancelled: cancelled)
                if cancelled() { throw CancellationError() }
                if scanResult.exceededLimit { throw IndexError("자동 갱신 범위를 초과했습니다. 직접 갱신해 주세요.") }
                guard !scanResult.dirs.isEmpty, !scanResult.unreadableDirectories.contains(path),
                      path == root || scanResult.issues.allSatisfy({ $0.path != path && ReadReason($0.code) == .permission }) else {
                    if scanResult.issues.contains(where: { $0.path == path && ReadReason($0.code) == .permission }) {
                        deniedSelection = path
                    }
                    throw ReadFailure(scope:path, issues:scanResult.issues)
                }
                tree = scanResult
            }
            if cancelled() { throw CancellationError() }
            progress("색인 저장 중")
            timing.prepare(total: (tree?.entries.count ?? 0) + 1, replacing: old != nil)
            let history = try MapHistory(db, store: self, scope: path, old: old)
            try db.exec("CREATE TABLE IF NOT EXISTS project_activity(path TEXT PRIMARY KEY,modified INTEGER NOT NULL)")
            if path == root {
                try db.exec("DELETE FROM project_activity")
            } else {
                let clear = try Statement(db, "DELETE FROM project_activity WHERE path=? OR (path>=? AND path<?)")
                try clear.bind(1,path); try clear.bind(2,path + "/"); try clear.bind(3,path + "0"); try clear.run()
            }
            let writer = try IndexWriter(db)
            if bulk {
                try db.exec("DROP INDEX IF EXISTS by_name; DROP INDEX IF EXISTS identity; DELETE FROM node")
                if onlyChild {
                    _ = try writer.add(parent: 0, name: "", kind: kindDir, bytes: 0, files: 0, folders: 1)
                }
            } else if let old {
                try writer.remove(old, parent: parent)
            }
            timing.inserting()
            // Root id is stable for readers and saved paths.
            if let tree {
                let total = tree.entries.count + 1
                let started = DispatchTime.now().uptimeNanoseconds
                var lastUpdate = started
                try writer.insert(tree, parent: parent, root: path == root, folderInfo: st, cancelled: cancelled) { processed in
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard now - lastUpdate >= 400_000_000 || processed == total else { return }
                    lastUpdate = now
                    let elapsed = Double(now - started) / 1_000_000_000
                    timing.storing(processed: processed, elapsed: elapsed)
                }
            } else if exists {
                let size = Int64(st.st_blocks) * 512
                _ = try writer.add(parent: parent, name: baseName(path), kind: st.st_mode & S_IFMT == S_IFLNK ? kindLink : kindFile,
                                   bytes: size, files: 1, folders: 0, device: st.st_dev, inode: st.st_ino, linked: st.st_nlink > 1)
                try writer.adjust(parent, bytes: size, files: 1, folders: 0)
            }
            if bulk {
                progress("검색용 색인 구성 중")
                timing.search(links:writer.links.count)
                try db.exec("CREATE UNIQUE INDEX by_name ON node(parent,name); CREATE INDEX identity ON node(dev,ino) WHERE ino!=0")
            }
            let checks = try retention.apply(to:writer, store:self, issues:tree?.issues ?? [],
                                             hadBaseline:history.hadBaseline, cancelled:cancelled,
                                             progress:timing.retaining)
            timing.links(writer.links.count)
            if path != root {
                let stamp = try Statement(db, "UPDATE project_activity SET modified=max(modified,?) WHERE path=?")
                let newest = writer.latestModification ?? (exists ? Int64(st.st_mtimespec.tv_sec) : Int64(Date().timeIntervalSince1970))
                var ancestor = parentDir(path)
                while Self.contained(ancestor,in:root) {
                    stamp.bind(1,newest); try stamp.bind(2,ancestor); try stamp.run()
                    if ancestor == root { break }
                    ancestor = parentDir(ancestor)
                }
            }
            try writer.settleLinks(root: root, recheck: !bulk, cancelled: cancelled, progress:timing.linking)
            timing.history()
            try history.finish(self, issues: tree?.issues ?? [], retainedChecks:checks)
            progress("변경 사항 적용 중")
            try timing.committing(db)
            completed = timing
            if cancelled() { throw CancellationError() }
        }
        completed?.committed(db)
        scanProgress?(IndexProgress(text: "색인 완료", fraction: 1))
    }

    private static func approximateRootEntries() -> Int? {
        var volumes = Set<[Int32]>()
        var total: UInt64 = 0
        for path in ["/", "/System/Volumes/Data"] {
            var fs = statfs()
            // On a merged APFS startup tree st_dev can match across these
            // mount points even though statfs reports separate inode counts.
            guard statfs(path, &fs) == 0, volumes.insert([fs.f_fsid.val.0, fs.f_fsid.val.1]).inserted else { continue }
            let files = UInt64(fs.f_files), free = UInt64(fs.f_ffree)
            total += files > free ? files - free : 0
        }
        return total > 0 && total <= UInt64(Int.max) ? Int(total) : nil
    }
}

struct Identity: Hashable { let dev: Int64; let ino: Int64 }

final class IndexWriter {
    let db: Database
    let insertNode: Statement
    let adjustParents: Statement
    var links = Set<Identity>()
    var observedSizes = [Identity: Int64]()
    var heldLinks = Set<Int64>()

    init(_ db: Database) throws {
        self.db = db
        insertNode = try Statement(db, "INSERT INTO node(parent,name,kind,bytes,files,folders,raw,dev,ino,linked) VALUES(?,?,?,?,?,?,?,?,?,?)")
        adjustParents = try Statement(db, """
        WITH RECURSIVE ancestors(id) AS (SELECT ? UNION SELECT n.parent FROM node n JOIN ancestors a ON n.id=a.id WHERE n.parent>0)
        UPDATE node SET bytes=bytes+?,files=files+?,folders=folders+? WHERE id IN ancestors
        """)
    }

    func adjust(_ parent: Int64, bytes: Int64, files: Int64, folders: Int64) throws {
        guard parent != 0 else { return }
        adjustParents.bind(1, parent); adjustParents.bind(2, bytes); adjustParents.bind(3, files); adjustParents.bind(4, folders)
        try adjustParents.run()
    }

    func add(parent: Int64, name: String, kind: UInt8, bytes: Int64, files: Int64, folders: Int64,
             device: Int32 = 0, inode: UInt64 = 0, linked: Bool = false, cachedRaw: Int64? = nil) throws -> Int64 {
        let dev = Int64(device), ino = Int64(bitPattern: inode)
        insertNode.bind(1, parent); try insertNode.bind(2, name); insertNode.bind(3, Int64(kind))
        insertNode.bind(4, bytes); insertNode.bind(5, files); insertNode.bind(6, folders)
        insertNode.bind(7, cachedRaw ?? (kind == kindDir ? 0 : bytes)); insertNode.bind(8, dev); insertNode.bind(9, ino)
        insertNode.bind(10, linked ? 1 : 0); try insertNode.run()
        if ino != 0 && (linked || (!links.isEmpty && links.contains(Identity(dev: dev, ino: ino)))) {
            let identity = Identity(dev: dev, ino: ino)
            links.insert(identity)
            if cachedRaw == nil { observedSizes[identity] = bytes }
            else { heldLinks.insert(sqlite3_last_insert_rowid(db.handle)) }
        }
        return sqlite3_last_insert_rowid(db.handle)
    }

    private(set) var latestModification: Int64?
    func insert(_ tree: ScanResult, parent: Int64, root: Bool, folderInfo: stat, cancelled: () -> Bool,
                progress: (Int) -> Void) throws {
        let totals = tree.totals()
        var counts = [Int64](repeating: 1, count: tree.dirs.count)
        for i in counts.indices.reversed() where i > 0 { counts[Int(tree.dirParent[i])] += counts[i] }
        var ids = [Int64](repeating: 0, count: counts.count)
        // Reuse the directory entry's identity from getattrlistbulk. No per-folder stat pass.
        var modified = tree.dirMtime, repositories = [Int]()
        for (offset, entry) in tree.entries.enumerated() {
            if offset.isMultiple(of: 8192), cancelled() { throw CancellationError() }
            if entry.child >= 0 { ids[Int(entry.child)] = Int64(offset) }
            let dir = Int(entry.dir)
            if entry.mtime > modified[dir] { modified[dir] = entry.mtime }
            if entry.name == ".git" && entry.kind != kindLink { repositories.append(dir) }
        }
        for i in modified.indices.reversed() where i > 0 {
            let parent = Int(tree.dirParent[i])
            if modified[i] > modified[parent] { modified[parent] = modified[i] }
        }
        latestModification = modified.first
        let activity = try Statement(db, "INSERT OR REPLACE INTO project_activity VALUES(?,?)")
        for i in repositories {
            try activity.bind(1,tree.dirs[i]); activity.bind(2,modified[i]); try activity.run()
        }
        var processed = 0
        for i in ids.indices {
            if i.isMultiple(of: 2048), cancelled() { throw CancellationError() }
            let source = i == 0 ? nil : tree.entries[Int(ids[i])]
            ids[i] = try add(parent: i == 0 ? parent : ids[Int(tree.dirParent[i])], name: root && i == 0 ? "" : baseName(tree.dirs[i]),
                             kind: kindDir, bytes: totals.alloc[i], files: totals.files[i], folders: counts[i],
                             device: source?.device ?? folderInfo.st_dev, inode: source?.inode ?? folderInfo.st_ino)
            processed += 1
            if processed.isMultiple(of: 256) || processed == tree.entries.count + 1 { progress(processed) }
        }
        for (i, entry) in tree.entries.enumerated() where entry.child < 0 {
            if i.isMultiple(of: 2048), cancelled() { throw CancellationError() }
            var dev = entry.device, ino = entry.inode
            if ino == 0 && entry.hasHardLinks {
                var st = stat()
                if lstat(tree.path(entry), &st) == 0 { dev = st.st_dev; ino = st.st_ino }
            }
            _ = try add(parent: ids[Int(entry.dir)], name: entry.name, kind: entry.kind, bytes: entry.alloc,
                        files: 1, folders: 0, device: dev, inode: ino, linked: entry.hasHardLinks)
            processed += 1
            if processed.isMultiple(of: 256) || processed == tree.entries.count + 1 { progress(processed) }
        }
        try adjust(parent, bytes: totals.alloc[0], files: totals.files[0], folders: counts[0])
    }

    func remove(_ old: Int64, parent: Int64) throws {
        let totals = try Statement(db, "SELECT bytes,files,folders FROM node WHERE id=?")
        totals.bind(1, old)
        guard try totals.next() else { return }
        try adjust(parent, bytes: -totals.int(0), files: -totals.int(1), folders: -totals.int(2))
        let branch = """
        WITH RECURSIVE branch(id) AS (SELECT ? UNION SELECT n.id FROM node n JOIN branch ON n.parent=branch.id)
        """
        let delete = try Statement(db, branch + " DELETE FROM node WHERE id IN branch RETURNING dev,ino,linked")
        delete.bind(1, old)
        while try delete.next() {
            if delete.int(2) != 0 && delete.int(1) != 0 {
                links.insert(Identity(dev: delete.int(0), ino: delete.int(1)))
            }
        }
    }

    func settleLinks(root: String, recheck: Bool, cancelled: () -> Bool, progress: (Int) -> Void) throws {
        guard !links.isEmpty else { return }
        let matches = try Statement(db, "SELECT id,parent,name,raw,bytes FROM node WHERE dev=? AND ino=? AND ino!=0")
        let getParent = try Statement(db, "SELECT parent,name FROM node WHERE id=?")
        let update = try Statement(db, "UPDATE node SET bytes=?,raw=?,linked=1 WHERE id=?")
        let discard = try Statement(db, "DELETE FROM node WHERE id=?")
        var paths = [Int64: String]()
        var visiting = Set<Int64>()
        func path(_ id: Int64) throws -> String {
            if id == 1 { return root }
            if let known = paths[id] { return known }
            guard visiting.insert(id).inserted else { throw IndexUnavailable() }
            defer { visiting.remove(id) }
            getParent.reset(); getParent.bind(1, id)
            guard try getParent.next() else { throw IndexError("하드 링크의 상위 폴더를 찾을 수 없습니다.") }
            let parent = getParent.int(0), name = getParent.text(1)
            let value = joinPath(try path(parent), name)
            paths[id] = value
            return value
        }
        var lastReport = ProcessInfo.processInfo.systemUptime
        for (offset,identity) in links.enumerated() {
            if offset > 0, offset.isMultiple(of:256), ProcessInfo.processInfo.systemUptime - lastReport >= 0.4 {
                progress(offset)
                lastReport = ProcessInfo.processInfo.systemUptime
            }
            if cancelled() { throw CancellationError() }
            matches.reset(); matches.bind(1, identity.dev); matches.bind(2, identity.ino)
            var rows: [(id: Int64, parent: Int64, name: String, raw: Int64, bytes: Int64)] = []
            while try matches.next() { rows.append((matches.int(0), matches.int(1), matches.text(2), matches.int(3), matches.int(4))) }
            var currentRaw = observedSizes[identity]
            if recheck {
                var live = rows
                live.removeAll(keepingCapacity: true)
                for row in rows {
                    if heldLinks.contains(row.id) { live.append(row); continue }
                    let filePath = joinPath(try path(row.parent), row.name)
                    var info = stat()
                    if lstat(filePath, &info) == 0 {
                        if Int64(info.st_dev) == identity.dev && Int64(bitPattern: info.st_ino) == identity.ino {
                            currentRaw = Int64(info.st_blocks) * 512
                            live.append(row)
                            continue
                        }
                    } else if errno == EPERM || errno == EACCES {
                        live.append(row)
                        continue
                    } else if errno != ENOENT && errno != ENOTDIR {
                        throw IndexError("하드 링크를 확인할 수 없어 기존 색인을 유지했습니다.")
                    }
                    // Only the stale cached name is removed. Never touch a source file.
                    discard.bind(1, row.id); try discard.run()
                    try adjust(row.parent, bytes: -row.bytes, files: -1, folders: 0)
                }
                rows = live
            }
            if rows.count == 1, rows[0].bytes == (currentRaw ?? rows[0].raw), rows[0].raw == rows[0].bytes { continue }
            let ordered = try rows.sorted { try joinPath(path($0.parent), $0.name) < joinPath(path($1.parent), $1.name) }
            for (i, row) in ordered.enumerated() {
                let raw = currentRaw ?? row.raw
                let size = i == 0 ? raw : 0
                update.bind(1, size); update.bind(2, raw); update.bind(3, row.id); try update.run()
                if size != row.bytes { try adjust(row.parent, bytes: size - row.bytes, files: 0, folders: 0) }
            }
        }
    }
}
