import FSQScan
import Darwin
import Foundation

// MARK: - External tools

func findTool(_ name: String) -> String? {
    #if FSQ_STANDALONE
    if name == "rg" {
        guard let executable = Bundle.main.executableURL else { return nil }
        let helper = executable.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("libexec/gaut-fsq/rg").path
        return FileManager.default.isExecutableFile(atPath: helper) ? helper : nil
    }
    #endif
    let dirs = (env["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
    return dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

func requireRg() throws -> String {
    guard let rg = findTool("rg") else { throw FsqError("ripgrep is missing; reinstall the distribution or install ripgrep for a source build") }
    return rg
}

/// Runs a tool via posix_spawn with stdin=/dev/null (a bare `rg` otherwise waits on stdin when not on a
/// TTY), streaming stdout line by line; stderr goes to a temp file (no pipe deadlock).
/// `onLine` returns false to stop reading (the process is then terminated).
@discardableResult
func runTool(_ exe: String, _ args: [String], cwd: String? = nil, delimiter: UInt8 = 10, onLine: (String) -> Bool) throws -> (status: Int32, stderr: String) {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw FsqError("pipe failed") }
    var errPath = Array((NSTemporaryDirectory() + "fsq-err-XXXXXX").utf8CString)
    let errFD = mkstemp(&errPath)
    guard errFD >= 0 else { throw FsqError("mkstemp failed") }
    let errFile = String(cString: errPath)
    defer { close(errFD); unlink(errFile) }

    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&fa, fds[1], 1)
    posix_spawn_file_actions_adddup2(&fa, errFD, 2)
    posix_spawn_file_actions_addclose(&fa, fds[0])
    if let c = cwd { posix_spawn_file_actions_addchdir_np(&fa, c) }

    let argv = ([exe] + args).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &fa, nil, argv, environ)
    close(fds[1])
    guard rc == 0 else { close(fds[0]); throw FsqError("cannot run \(exe): \(String(cString: strerror(rc)))") }

    var pending: [UInt8] = []
    var stopped = false
    let bufSize = 1 << 16
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
    defer { buf.deallocate() }
    reading: while true {
        let n = read(fds[0], buf, bufSize)
        if n <= 0 { break }
        var start = 0
        for i in 0 ..< n where buf[i] == delimiter {
            pending.append(contentsOf: UnsafeBufferPointer(start: buf + start, count: i - start))
            let line = String(decoding: pending, as: UTF8.self)
            pending.removeAll(keepingCapacity: true)
            start = i + 1
            if !onLine(line) { stopped = true; kill(pid, SIGTERM); break reading }
        }
        pending.append(contentsOf: UnsafeBufferPointer(start: buf + start, count: n - start))
    }
    if !stopped && !pending.isEmpty { _ = onLine(String(decoding: pending, as: UTF8.self)) }
    close(fds[0])
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    let exit: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    let errText = (try? String(contentsOfFile: errFile, encoding: .utf8)).map { String($0.prefix(65536)) } ?? ""
    return (stopped ? 0 : exit, errText)
}

/// Shows at most `limit` lines; counts the rest (up to a cap) so the agent knows output was cut.
func runCapped(_ exe: String, _ args: [String], limit: Int, okStatuses: Set<Int32> = [0, 1]) throws {
    var shown = 0, hidden = 0
    let cap = 100_000
    let r = try runTool(exe, args) { line in
        if shown < limit { say(line); shown += 1 } else { hidden += 1 }
        return hidden < cap
    }
    let errs = r.stderr.split(separator: "\n").map(String.init)
    if !okStatuses.contains(r.status) {
        throw FsqError("\(baseName(exe)) exited \(r.status): \(errs.prefix(3).joined(separator: " | "))")
    }
    if shown == 0 { noResults() }
    if hidden >= cap { if !sink.json { say("… \(cap.formatted())+ more lines (raise --limit or narrow the query)") } } else { moreNote(hidden, unit: "lines") }
    if !errs.isEmpty && !sink.json { warn("[\(errs.count) warning(s) suppressed, e.g. \(errs[0].prefix(120))]") }
}

// MARK: - File listing shared by tree/find

struct Listed {
    var rel: String   // path relative to the root
    var isDir: Bool
    var alloc: Int64
    var mtime: Int64
}

/// Lists everything under `root`. Default: gitignore-aware and without hidden files (via `rg --files`),
/// with directories derived from file paths. `all`: everything, via the fast scanner.
func listTree(_ root: String, all: Bool, withSizes: Bool) throws -> [Listed] {
    var out: [Listed] = []
    if all {
        let r = scan([root])
        let rootLen = root == "/" ? 1 : root.count + 1
        for e in r.entries {
            let full = r.path(e)
            out.append(Listed(rel: String(full.dropFirst(rootLen)), isDir: e.kind == UInt8(ascii: "d"), alloc: e.alloc, mtime: e.mtime))
        }
        return out
    }
    let rg = try requireRg()
    var files: [String] = []
    let r = try runTool(rg, ["--files", "--null", "--color", "never", "."], cwd: root, delimiter: 0) { line in
        files.append(line.hasPrefix("./") ? String(line.dropFirst(2)) : line); return true
    }
    if r.status != 0 && r.status != 1 { throw FsqError("rg --files failed: \(r.stderr.prefix(200))") }
    var dirs = Set<String>()
    for f in files {
        var p = parentDir(f)
        while p != "." && p != "/" && !dirs.contains(p) { dirs.insert(p); p = parentDir(p) }
        var st = stat()
        if withSizes, lstat(root + "/" + f, &st) == 0 {
            out.append(Listed(rel: f, isDir: false, alloc: Int64(st.st_blocks) * 512, mtime: Int64(st.st_mtimespec.tv_sec)))
        } else {
            out.append(Listed(rel: f, isDir: false, alloc: 0, mtime: 0))
        }
    }
    for d in dirs { out.append(Listed(rel: d, isDir: true, alloc: 0, mtime: 0)) }
    return out
}

func compileRegex(_ p: String) throws -> NSRegularExpression {
    do { return try NSRegularExpression(pattern: p, options: smartCaseSensitive(p) ? [] : [.caseInsensitive]) }
    catch { throw FsqError("invalid regex: \(p)") }
}

func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}

func rootDir(_ p: String?) throws -> String {
    let r = absPath(p ?? ".")
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: r, isDirectory: &isDir), isDir.boolValue else { throw FsqError("not a directory: \(p ?? ".")") }
    return r
}

// MARK: - tree

let treeSpec: [String: String] = commonSpec.merging([
    "-L": "depth=", "--depth": "depth=", "-p": "pattern=", "--pattern": "pattern=", "-d": "dirs", "--dirs": "dirs",
    "-a": "all", "--all": "all", "-s": "sort=", "--sort": "sort=", "--max-children": "max-children=",
]) { a, _ in a }

final class TNode {
    let name: String
    let isDir: Bool
    var alloc: Int64 = 0
    var files = 0
    var kids: [String: TNode] = [:]
    var keep = false
    init(_ n: String, _ d: Bool) { name = n; isDir = d }
}

func cmdTree(_ argv: [String]) throws {
    let a = try Args(argv, treeSpec)
    let root = try rootDir(a.pos.first)
    let re = try a.str("pattern").map(compileRegex)
    let depth = try a.int("depth", re == nil ? 3 : 64)
    let limit = try a.int("limit", 300)
    let maxKids = try a.int("max-children", 40)
    let bySize = (a.str("sort") ?? "name") == "size"

    let top = TNode(baseName(root).isEmpty ? "/" : baseName(root), true)
    for item in try listTree(root, all: a.has("all"), withSizes: true) {
        var node = top
        let comps = item.rel.split(separator: "/").map(String.init)
        for (i, c) in comps.enumerated() {
            let last = i == comps.count - 1
            if let k = node.kids[c] { node = k } else {
                let k = TNode(c, last ? item.isDir : true)
                node.kids[c] = k
                node = k
            }
        }
        if !item.isDir { node.alloc = item.alloc }
    }
    func roll(_ n: TNode) {
        guard n.isDir else { n.files = 1; return }
        for k in n.kids.values { roll(k); n.alloc += k.alloc; n.files += k.files }
    }
    roll(top)
    if let re {
        func mark(_ n: TNode) -> Bool {
            var any = matches(re, n.name)
            for k in n.kids.values where mark(k) { any = true }
            n.keep = any
            return any
        }
        _ = mark(top)
        top.keep = true
    }

    var lines = 0, hidden = 0
    func emit(_ n: TNode, _ prefix: String, _ connector: String, _ level: Int, _ relPath: String) {
        if lines >= limit { hidden += 1; return }
        lines += 1
        if sink.json {
            var o: [String: Any] = ["path": relPath, "kind": n.isDir ? "d" : "f", "alloc": n.alloc, "depth": level]
            if n.isDir { o["nfiles"] = n.files }
            sink.emit(o)
        } else {
            let label = n.isDir ? "\(n.name)/" : n.name
            say("\(human(n.alloc).leftPad(7))  \(prefix)\(connector)\(label)")
        }
        guard n.isDir, level < depth else { return }
        var kids = n.kids.values.filter { re == nil || $0.keep }
        if a.has("dirs") { kids = kids.filter(\.isDir) }
        kids.sort { x, y in
            if x.isDir != y.isDir { return x.isDir }
            return bySize ? x.alloc > y.alloc : x.name.localizedStandardCompare(y.name) == .orderedAscending
        }
        let shownKids = kids.prefix(maxKids)
        let childPrefix = level == 0 ? "" : prefix + (connector == "└── " ? "    " : "│   ")
        for (i, k) in shownKids.enumerated() {
            let isLast = i == shownKids.count - 1 && kids.count <= maxKids
            emit(k, childPrefix, isLast ? "└── " : "├── ", level + 1, relPath.isEmpty ? k.name : relPath + "/" + k.name)
        }
        if kids.count > maxKids, lines < limit, !sink.json {
            let rest = kids.dropFirst(maxKids)
            let sz = rest.reduce(Int64(0)) { $0 + $1.alloc }
            say("\(human(sz).leftPad(7))  \(childPrefix)└── … \(rest.count) more (raise --max-children)")
            lines += 1
        }
    }
    emit(top, "", "", 0, "")
    moreNote(hidden, unit: "entries")
    if !a.has("all") && !sink.json { say("(gitignored and hidden files omitted; sizes cover shown files only — use --all for everything, `gaut-fsq du` for real disk usage)") }
}

// MARK: - find

let findSpec: [String: String] = commonSpec.merging([
    "-t": "type=", "--type": "type=", "-e": "ext=", "--ext": "ext=", "-p": "full", "--full-path": "full",
    "-a": "all", "--all": "all", "--abs": "abs",
]) { a, _ in a }

func cmdFind(_ argv: [String]) throws {
    let a = try Args(argv, findSpec)
    let pattern = a.pos.first
    let given = a.pos.count > 1 ? a.pos[1] : nil
    let root = try rootDir(given)
    let re = try pattern.map(compileRegex)
    let type = a.str("type")
    if let t = type, !["f", "d"].contains(t) { throw FsqError("--type is f or d") }
    let ext = a.str("ext").map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }.map { $0.lowercased() }
    let limit = try a.int("limit", 200)

    var hits: [Listed] = []
    for item in try listTree(root, all: a.has("all"), withSizes: false) {
        if let t = type, (t == "d") != item.isDir { continue }
        if let ext, item.isDir || !item.rel.lowercased().hasSuffix("." + ext) { continue }
        if let re, !matches(re, a.has("full") ? item.rel : baseName(item.rel)) { continue }
        hits.append(item)
    }
    hits.sort { $0.rel < $1.rel }
    let prefix: String = a.has("abs") ? (root == "/" ? "/" : root + "/") : (given.map { $0.hasSuffix("/") ? $0 : $0 + "/" } ?? "")
    for h in hits.prefix(limit) {
        let p = prefix + h.rel + (h.isDir ? "/" : "")
        if sink.json { sink.emit(["path": p, "kind": h.isDir ? "d" : "f"]) } else { say(p) }
    }
    if hits.isEmpty { noResults() }
    moreNote(hits.count - min(hits.count, limit))
}

// MARK: - du

let duSpec: [String: String] = commonSpec.merging([
    "-d": "depth=", "--depth": "depth=", "-F": "files", "--files": "files", "--top": "top=", "--count-links": "count-links",
]) { a, _ in a }

func cmdDu(_ argv: [String]) throws {
    let a = try Args(argv, duSpec)
    let root = try rootDir(a.pos.first)
    let depth = max(1, try a.int("depth", 1))
    let limit = try a.int("limit", 25)
    let top = try a.int("top", depth == 1 ? limit : 10)
    let t0 = Date()
    let unique = !a.has("count-links")
    let r = scan([root], readLinkCounts: unique)
    if unique { r.countLinkedBlocksOnce() }
    let (al, _, nf) = r.totals()

    guard !al.isEmpty else { throw FsqError("directory disappeared during scan") }
    if sink.json { sink.emit(["path": root, "alloc": al[0], "nfiles": nf[0], "total": true]) }
    else { say("\(human(al[0]).leftPad(8)) = \(root)/ (\(nf[0].formatted()) files, scanned in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s, unreadable \(r.errors))") }

    if a.has("files") {
        let files = r.entries.filter { $0.kind != UInt8(ascii: "d") }.sorted { $0.alloc > $1.alloc }
        for e in files.prefix(limit) {
            if sink.json { sink.emit(["path": r.path(e), "alloc": e.alloc, "size": e.size, "mtime": e.mtime]) }
            else { say("\(human(e.alloc).leftPad(8))   \(fmtDate(e.mtime)) \(r.path(e))") }
        }
        moreNote(files.count - min(files.count, limit), unit: "files")
        return
    }

    var kidsOf: [Int32: [Entry]] = [:]
    for e in r.entries { kidsOf[e.dir, default: []].append(e) }
    func size(_ e: Entry) -> Int64 { e.child >= 0 ? al[Int(e.child)] : e.alloc }
    var lines = 0
    func show(_ dir: Int32, _ level: Int, _ prefix: String) {
        let kids = (kidsOf[dir] ?? []).sorted { size($0) > size($1) }
        let shown = kids.prefix(top)
        for (i, e) in shown.enumerated() {
            guard lines < limit * depth else { return }
            lines += 1
            let last = i == shown.count - 1 && kids.count <= top
            if sink.json {
                var o: [String: Any] = ["path": r.path(e), "kind": e.child >= 0 ? "d" : "f", "alloc": size(e), "depth": level]
                if e.child >= 0 { o["nfiles"] = nf[Int(e.child)] }
                sink.emit(o)
            } else {
                let label = e.child >= 0 ? "\(e.name)/ (\(nf[Int(e.child)].formatted()) files)" : e.name
                say("\(human(size(e)).leftPad(8)) \(prefix)\(last ? "└── " : "├── ")\(label)")
            }
            if e.child >= 0 && level < depth { show(e.child, level + 1, prefix + (last ? "    " : "│   ")) }
        }
        if kids.count > top && !sink.json {
            let rest = kids.dropFirst(top).reduce(Int64(0)) { $0 + size($1) }
            say("\(human(rest).leftPad(8)) \(prefix)└── … \(kids.count - top) more")
        }
    }
    show(0, 1, "")
}

// MARK: - grep

let grepSpec: [String: String] = commonSpec.merging([
    "-l": "files", "--files": "files", "-c": "count", "--count": "count", "-t": "type=", "--type": "type=",
    "-g": "glob=", "--glob": "glob=", "-C": "context=", "--context": "context=", "-U": "multiline", "--multiline": "multiline",
    "-m": "per-file=", "--per-file": "per-file=", "-a": "all", "--all": "all", "-F": "fixed", "--fixed": "fixed",
]) { a, _ in a }

func cmdGrep(_ argv: [String]) throws {
    let a = try Args(argv, grepSpec)
    guard let pattern = a.pos.first else { throw FsqError("usage: gaut-fsq grep PATTERN [PATH]") }
    let path = a.pos.count > 1 ? a.pos[1] : "."
    let rg = try requireRg()
    var args = ["--color", "never", "-S", "-M", "300", "--max-columns-preview"]
    if sink.json { args.append("--json") } else { args += ["-n", "--no-heading"] }
    if a.has("all") { args.append("-uu") }
    if a.has("files") { args.append("-l") }
    if a.has("count") { args.append("-c") }
    if a.has("fixed") { args.append("-F") }
    if let t = a.str("type") { args += ["-t", t] }
    if let g = a.str("glob") { args += ["-g", g] }
    if let c = a.str("context") { args += ["-C", c] }
    if a.has("multiline") { args += ["-U", "--multiline-dotall"] }
    if let m = a.str("per-file") { args += ["-m", m] }
    args += ["-e", pattern, "--", expandTilde(path)]  // explicit path: never let rg read stdin
    try runCapped(rg, args, limit: try a.int("limit", 200))
}
