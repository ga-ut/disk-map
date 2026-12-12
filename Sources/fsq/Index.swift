import FSQScan
import Darwin
import Foundation

/// Index file: Parquet (zstd), one row per entry under the configured roots.
///   path, parent, name, kind(f|d|l), size, alloc, nfiles(dirs), depth, mtime
/// Directory rows carry recursive totals (size/alloc/nfiles). Root rows have parent = NULL.
///
/// Full build: totals are computed in Swift from the scan; DuckDB only writes Parquet.
/// Partial refresh: the old index is streamed through (never loaded), the refreshed subtrees are
/// replaced, and only their ancestors' totals are patched by the size delta.

let indexSpec: [String: String] = commonSpec.merging([
    "--full": "full", "-j": "threads=", "--threads": "threads=", "-q": "quiet", "--quiet": "quiet",
]) { a, _ in a }

private let csvColumns = """
    {'path':'VARCHAR','parent':'VARCHAR','name':'VARCHAR','kind':'VARCHAR','size':'BIGINT',
     'alloc':'BIGINT','nfiles':'BIGINT','depth':'BIGINT','mtime':'BIGINT'}
    """
private let outCols = """
    path, parent, name, kind, size::BIGINT AS size, alloc::BIGINT AS alloc, nfiles::BIGINT AS nfiles,
    depth::INTEGER AS depth
    """

private func depthOf(_ p: String) -> Int64 { Int64(p.utf8.reduce(0) { $1 == 47 ? $0 + 1 : $0 }) }

private struct Tot { var alloc: Int64 = 0, size: Int64 = 0, files: Int64 = 0 }

/// Rows go to a scratch CSV while scanning (RFC 4180 quoting, so names with commas, quotes or
/// newlines survive), then DuckDB streams CSV → Parquet without materializing a table. Scanner threads
/// format rows locally and only hold the lock for one buffered fwrite.
private final class RowWriter {
    private let fp: UnsafeMutablePointer<FILE>
    private let lock = NSLock()
    let path: String
    private var closed = false
    private var writeFailed = false

    init(_ path: String) throws {
        guard let f = fopen(path, "w") else { throw FsqError("cannot write \(path)") }
        fp = f
        self.path = path
        setvbuf(fp, nil, _IOFBF, 1 << 22)
    }

    deinit { if !closed { fclose(fp) } }

    func close() throws {
        closed = true
        let status = fclose(fp)
        if status != 0 || writeFailed { throw FsqError("write failed: \(path) (disk full?)") }
    }

    private static func str(_ b: inout [UInt8], _ s: String) {
        b.append(34)
        for c in s.utf8 { if c == 34 { b.append(34) }; b.append(c) }
        b.append(34)
    }

    private static func num(_ b: inout [UInt8], _ v: Int64) {
        if v == 0 { b.append(48); return }
        var x = v.magnitude
        if v < 0 { b.append(45) }
        var tmp: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var n = 0
        withUnsafeMutableBytes(of: &tmp) { t in
            while x > 0 { t[n] = UInt8(48 + x % 10); x /= 10; n += 1 }
            for i in stride(from: n - 1, through: 0, by: -1) { b.append(t[i]) }
        }
    }

    /// path,parent,name,kind,size,alloc,nfiles,depth,mtime — nil parent/nfiles become NULL.
    static func row(_ b: inout [UInt8], path: String, parent: String?, name: String, kind: UInt8,
                    size: Int64, alloc: Int64, nfiles: Int64?, mtime: Int64) {
        str(&b, path); b.append(44)
        if let p = parent { str(&b, p) }; b.append(44)
        str(&b, name); b.append(44)
        b.append(kind); b.append(44)
        num(&b, size); b.append(44)
        num(&b, alloc); b.append(44)
        if let n = nfiles { num(&b, n) }; b.append(44)
        num(&b, depthOf(path)); b.append(44)
        num(&b, mtime); b.append(10)
    }

    func write(_ b: [UInt8]) {
        lock.lock()
        if b.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, fp) }) != b.count { writeFailed = true }
        lock.unlock()
    }

    /// Scanner callback: one directory's files and symlinks.
    func files(_ dir: String, _ files: ArraySlice<Entry>) {
        var b: [UInt8] = []
        b.reserveCapacity(files.count * 128)
        for e in files {
            RowWriter.row(&b, path: joinPath(dir, e.name), parent: dir, name: e.name, kind: e.kind,
                          size: e.size, alloc: e.alloc, nfiles: nil, mtime: e.mtime)
        }
        write(b)
    }

    /// A directory row with recursive totals. `parent == nil` marks an index root (name = path).
    func dir(_ path: String, parent: String?, _ t: Tot, mtime: Int64) {
        var b: [UInt8] = []
        RowWriter.row(&b, path: path, parent: parent, name: parent == nil ? path : baseName(path), kind: kindDir,
                      size: t.size, alloc: t.alloc, nfiles: t.files, mtime: mtime)
        write(b)
    }
}

private func lstatMtime(_ p: String) -> Int64? {
    var st = stat()
    return lstat(p, &st) == 0 ? Int64(st.st_mtimespec.tv_sec) : nil
}

private func outermost(_ paths: [String]) -> [String] {
    var result: [String] = []
    for path in Set(paths).sorted() where !result.contains(where: { isUnder(path, $0) }) {
        result.append(path)
    }
    return result
}

private func containsPath(_ root: String, _ path: String) -> Bool {
    path == root || isUnder(path, root)
}

// Canonicalize the containing directory, retaining the final symlink as an entry.
private func entryPath(_ path: String) -> String {
    let url = URL(fileURLWithPath: expandTilde(path)).standardizedFileURL
    if url.path == "/" { return "/" }
    return joinPath(absPath(url.deletingLastPathComponent().path), url.lastPathComponent)
}

private func directoryExists(_ path: String) throws -> Bool {
    var st = stat()
    if lstat(path, &st) == 0 { return (st.st_mode & S_IFMT) == S_IFDIR }
    if errno == ENOENT || errno == ENOTDIR { return false }
    throw FsqError("cannot inspect \(path): \(String(cString: strerror(errno)))")
}

// Rescan the shallowest changed directory on the requested branch. This also picks
// up siblings of a newly created ancestor. Files and deletions refresh their parent.
private func refreshDirectories(_ paths: [String], roots: [String], db: DB) throws -> [String] {
    let branches = try paths.map { path -> [String] in
        guard let root = roots.first(where: { containsPath($0, path) }) else {
            throw FsqError("gaut-fsq index PATH refreshes a subtree of the indexed roots: \(roots.joined(separator: ":"))")
        }
        var branch = [path]
        while branch.last! != root { branch.append(parentDir(branch.last!)) }
        return Array(branch.reversed())
    }
    let candidates = Set(branches.joined()).map(sqlLit).joined(separator: ",")
    var indexedDirs = Set<String>()
    try db.each("SELECT path FROM read_parquet(\(sqlLit(indexPath))) WHERE kind='d' AND path IN (\(candidates))") {
        indexedDirs.insert($0[0].str)
    }
    return try outermost(branches.map { branch in
        for dir in branch {
            if try !directoryExists(dir) {
                guard dir != branch[0] else { throw FsqError("index root is unavailable: \(dir)") }
                return parentDir(dir)
            }
            if !indexedDirs.contains(dir) { return dir }
        }
        return branch.last!
    })
}

func cmdIndex(_ argv: [String]) throws {
    let a = try Args(argv, indexSpec)
    let threads = try a.int("threads", 8)
    guard (1...256).contains(threads) else { throw FsqError("--threads must be between 1 and 256") }
    let quiet = a.has("quiet")
    try FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
    let cache = absPath(cacheDir)
    let lockFD = open(cacheDir + "/index.lock", O_CREAT | O_RDWR, 0o600)
    guard lockFD >= 0 else { throw FsqError("cannot open the index lock") }
    defer { close(lockFD) }
    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw FsqError("another gaut-fsq index is already running") }
    cleanStaleScratch()

    let db = try DB(memoryLimit: env["FSQ_MEMORY_LIMIT"] ?? "1GB")
    var partial = !a.pos.isEmpty && !a.has("full")
    let roots: [String]
    var req: [String] = []
    if partial {
        guard FileManager.default.fileExists(atPath: indexPath) else {
            throw FsqError("no index yet — run gaut-fsq index first")
        }
        roots = try db.rows("SELECT path FROM read_parquet(\(sqlLit(indexPath))) WHERE parent IS NULL").map { $0[0].str }
        let requested = a.pos.map(entryPath)
        guard !requested.contains(where: { containsPath(cache, $0) }) else { throw FsqError("the index cache is excluded") }
        req = try refreshDirectories(requested, roots: roots, db: db)
        // Rebuild pre-release snapshots once to remove previously indexed cache rows.
        if readMeta()?["format"] as? Int != 1 { partial = false }
    } else {
        roots = outermost(a.pos.isEmpty ? configuredRoots : a.pos.map(absPath))
    }
    guard !roots.isEmpty else { throw FsqError("no index roots configured") }
    for root in roots {
        guard !containsPath(cache, root) else { throw FsqError("an index root cannot be inside the index cache") }
        if !partial, try !directoryExists(root) { throw FsqError("not a directory: \(root)") }
    }
    let scanRoots = partial ? req : roots

    let csvPath = cacheDir + "/scan-\(getpid()).csv"
    defer { unlink(csvPath) }
    let out = try RowWriter(csvPath)

    let t0 = Date()
    let r = scan(scanRoots, threads: threads, keepEntries: false, excluding: cache, onFiles: out.files)
    let tScan = Date().timeIntervalSince(t0)
    let (al, sz, nf) = r.totals()
    let rootIds = r.dirParent.indices.filter { r.dirParent[$0] == -1 }
    let scanned = rootIds.reduce(0) { $0 + Int(nf[$1]) } + r.dirs.count - rootIds.count  // files + subdirs
    if !quiet && !sink.capture { warn("scanned \(scanned.formatted()) entries in \(String(format: "%.1f", tScan))s (unreadable: \(r.errors))") }
    var rootId: [String: Int] = [:]
    for (i, d) in r.dirs.enumerated() where r.dirParent[i] == -1 { rootId[d] = i }
    for root in scanRoots where rootId[root] == nil { throw FsqError("directory disappeared during scan: \(root)") }
    for id in 0 ..< r.dirs.count where r.dirParent[id] >= 0 {  // every scanned subdirectory, with totals
        out.dir(r.dirs[id], parent: r.dirs[Int(r.dirParent[id])], Tot(alloc: al[id], size: sz[id], files: nf[id]), mtime: r.dirMtime[id])
    }
    // The Parquet writer buffers a row group per thread; few threads keep memory within the limit.
    try db.exec("SET threads=\(env["FSQ_BUILD_THREADS"] ?? "4")")
    let csv = "read_csv(\(sqlLit(csvPath)), header=false, auto_detect=false, delim=',', quote='\"', escape='\"', columns=\(csvColumns))"
    let tmp = indexPath + ".tmp"
    let copyOpts = "(FORMAT parquet, COMPRESSION zstd, ROW_GROUP_SIZE 122880)"

    if !partial {
        for root in roots {
            let t = rootId[root].map { Tot(alloc: al[$0], size: sz[$0], files: nf[$0]) } ?? Tot()
            out.dir(root, parent: nil, t, mtime: lstatMtime(root) ?? Int64(Date().timeIntervalSince1970))
        }
        try out.close()
        try db.exec("COPY (SELECT \(outCols), to_timestamp(mtime) AS mtime FROM \(csv)) TO \(sqlLit(tmp)) \(copyOpts)")
    } else {
        // Old totals of each refreshed subtree root and of all its ancestors up to the index root.
        var ancestors: [String: String] = [:]  // ancestor → its index root
        for q in req {
            if roots.contains(q) { continue }
            let t = roots.first { isUnder(q, $0) }!
            var d = parentDir(q)
            while true { ancestors[d] = t; if d == t || d == "/" { break }; d = parentDir(d) }
        }
        let lookup = Array(Set(req).union(ancestors.keys))
        var old: [String: Tot] = [:]
        try db.each("""
            SELECT path, alloc, size, coalesce(nfiles,1)::BIGINT FROM read_parquet(\(sqlLit(indexPath)))
            WHERE path IN (\(lookup.map(sqlLit).joined(separator: ",")))
            """) { old[$0[0].str] = Tot(alloc: $0[1].int, size: $0[2].int, files: $0[3].int) }

        // Replace each subtree root row, and push its delta up the ancestor chain.
        var delta: [String: Tot] = [:]
        for q in req {
            var new = Tot()
            if let id = rootId[q], let m = lstatMtime(q) {
                new = Tot(alloc: al[id], size: sz[id], files: nf[id])
                out.dir(q, parent: roots.contains(q) ? nil : parentDir(q), new, mtime: m)
            }
            if roots.contains(q) { continue }
            let o = old[q] ?? Tot()
            var d = parentDir(q)
            while true {
                var x = delta[d] ?? Tot()
                x.alloc += new.alloc - o.alloc; x.size += new.size - o.size; x.files += new.files - o.files
                delta[d] = x
                if d == ancestors[d] || d == "/" { break }
                d = parentDir(d)
            }
        }
        for (d, dt) in delta {
            let o = old[d] ?? Tot()  // an ancestor missing from the index (created since the last build) gets a fresh row
            let t = Tot(alloc: o.alloc + dt.alloc, size: o.size + dt.size, files: o.files + dt.files)
            let isRoot = d == ancestors[d]
            out.dir(d, parent: isRoot ? nil : parentDir(d), t, mtime: lstatMtime(d) ?? Int64(Date().timeIntervalSince1970))
        }
        try out.close()
        let replaced = req.map { "NOT starts_with(path, \(sqlLit($0 == "/" ? "/" : $0 + "/")))" }.joined(separator: " AND ")
        try db.exec("""
            COPY (
              SELECT \(outCols), mtime::TIMESTAMPTZ AS mtime FROM read_parquet(\(sqlLit(indexPath)))
              WHERE \(replaced) AND path NOT IN (\(lookup.map(sqlLit).joined(separator: ",")))
              UNION ALL
              SELECT \(outCols), to_timestamp(mtime) AS mtime FROM \(csv)
            ) TO \(sqlLit(tmp)) \(copyOpts)
            """)
    }

    let n = try db.rows("SELECT count(*)::BIGINT FROM read_parquet(\(sqlLit(tmp)))")[0][0].int
    guard rename(tmp, indexPath) == 0 else { throw FsqError("could not move index into place") }
    let total = Date().timeIntervalSince(t0)
    let meta: [String: Any] = [
        "format": 1, "entries": n, "roots": roots, "built": Int(Date().timeIntervalSince1970), "version": fsqVersion,
        "mode": partial ? "partial" : "full", "refreshed": partial ? req : roots,
        "scan_seconds": (tScan * 10).rounded() / 10, "total_seconds": (total * 10).rounded() / 10, "unreadable": r.errors,
    ]
    if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: metaPath), options: .atomic)
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: indexPath)[.size] as? Int64) ?? 0
    let what = partial ? "refreshed \(req.count) subtree(s) (\(scanned.formatted()) entries scanned)" : "\(scanned.formatted()) entries scanned"
    let msg = "\(what) → index has \(n.formatted()) entries; \(String(format: "%.1f", total))s total (scan \(String(format: "%.1f", tScan))s); \(human(size)) at \(indexPath)"
    if sink.json { sink.emit(meta) } else if !quiet || sink.capture { say(msg) }
}

/// Removes scratch files left by gaut-fsq processes that were killed mid-run (scan CSVs can be ~1GB).
/// Called while holding the index lock, so no other build is using them.
private func cleanStaleScratch() {
    let fm = FileManager.default
    for name in (try? fm.contentsOfDirectory(atPath: cacheDir)) ?? [] {
        let pidPart: Substring
        if name.hasPrefix("scan-"), name.hasSuffix(".csv") { pidPart = name.dropFirst(5).dropLast(4) }
        else if name.hasPrefix("duckdb-tmp-") { pidPart = name.dropFirst(11) }
        else if name == "index.parquet.tmp" { try? fm.removeItem(atPath: cacheDir + "/" + name); continue }
        else { continue }
        guard let pid = Int32(pidPart), pid != getpid() else { continue }
        if kill(pid, 0) != 0 && errno == ESRCH { try? fm.removeItem(atPath: cacheDir + "/" + name) }
    }
}

func readMeta() -> [String: Any]? {
    guard let d = FileManager.default.contents(atPath: metaPath) else { return nil }
    return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
}

/// Prints "[index 2.3h old · …]" and warns when stale. Throws if there is no index.
@discardableResult
func indexBanner() throws -> Double {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: indexPath),
          let m = attrs[.modificationDate] as? Date
    else { throw FsqError("no index yet — run `gaut-fsq index`") }
    let age = Date().timeIntervalSince(m)
    let meta = readMeta()
    let entries = (meta?["entries"] as? Int).map { $0.formatted() } ?? "?"
    let roots = (meta?["roots"] as? [String])?.joined(separator: ":") ?? "?"
    if !sink.json {
        say("[index \(fmtAge(age)) old · \(entries) entries · \(roots)]")
        if age > 86400 { say("[warning: index is over a day old — run `gaut-fsq index` to refresh]") }
    }
    return age
}
