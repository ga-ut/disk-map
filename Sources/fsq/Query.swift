import Foundation

// MARK: - locate: regex over every indexed path

let locateSpec: [String: String] = commonSpec.merging([
    "-u": "under=", "--under": "under=", "-n": "name", "--name": "name", "-t": "type=", "--type": "type=",
    "--min": "min=", "-c": "changed=", "--changed": "changed=", "-s": "sort=", "--sort": "sort=",
]) { a, _ in a }

func cmdLocate(_ argv: [String]) throws {
    let a = try Args(argv, locateSpec)
    var w: [String] = []
    if let p = a.pos.first {
        let col = a.has("name") ? "name" : "path"
        w.append("regexp_matches(\(col), \(sqlLit(p)), \(sqlLit(smartCaseSensitive(p) ? "" : "i")))")
    }
    if a.pos.count > 1 { throw FsqError("locate takes one PATTERN; restrict the subtree with --under PATH") }
    if let u = a.str("under") { w.append("starts_with(path, \(sqlLit(absPath(u) == "/" ? "/" : absPath(u) + "/")))") }
    if let t = a.str("type") {
        guard ["f", "d", "l"].contains(t) else { throw FsqError("--type is f, d or l") }
        w.append("kind = \(sqlLit(t))")
    }
    if let m = a.str("min") { w.append("alloc >= \(try parseSize(m))") }
    if let c = a.str("changed") { w.append("mtime >= now() - INTERVAL \(try parseAge(c)) SECOND") }
    let order: String
    switch a.str("sort") ?? "size" {
    case "size": order = "alloc DESC"
    case "mtime": order = "mtime DESC"
    case "path": order = "path"
    case let s: throw FsqError("--sort is size, mtime or path (got \(s))")
    }
    try runIndexQuery(where: w, order: order, limit: try a.int("limit", 50))
}

// MARK: - big: biggest children / files / dirs below a path

let bigSpec: [String: String] = commonSpec.merging([
    "-f": "files", "--files": "files", "-d": "dirs", "--dirs": "dirs",
]) { a, _ in a }

func cmdBig(_ argv: [String]) throws {
    let a = try Args(argv, bigSpec)
    let base = absPath(a.pos.first ?? home)
    let limit = try a.int("limit", 25)
    var w = ["starts_with(path, \(sqlLit(base == "/" ? "/" : base + "/")))"]
    if a.has("files") { w.append("kind = 'f'") } else if a.has("dirs") { w.append("kind = 'd'") } else { w.append("parent = \(sqlLit(base))") }
    try runIndexQuery(where: w, order: "alloc DESC", limit: limit, header: a.has("files") || a.has("dirs") ? nil : base)
}

private func runIndexQuery(where w: [String], order: String, limit: Int, header: String? = nil) throws {
    try indexBanner()
    let db = try DB(memoryLimit: "2GB")
    let src = "read_parquet(\(sqlLit(indexPath)))"
    if let h = header {
        let r = try db.rows("SELECT alloc, coalesce(nfiles,0)::BIGINT FROM \(src) WHERE path = \(sqlLit(h))")
        if let t = r.first {
            if sink.json { sink.emit(["path": h, "kind": "d", "alloc": t[0].int, "nfiles": t[1].int, "total": true]) }
            else { say("\(human(t[0].int).leftPad(8)) = \(h == "/" ? "/" : h + "/") (\(t[1].int.formatted()) files)") }
        } else if !sink.json {
            say("(\(h) is not in the index — outside the indexed roots, or created after the last `gaut-fsq index`)")
        }
    }
    let whereSQL = w.isEmpty ? "" : "WHERE " + w.joined(separator: " AND ")
    var shown = 0
    // Top-N and the match count as separate queries: a window count would buffer every match,
    // while ORDER BY … LIMIT keeps only a small heap.
    try db.each("""
        SELECT path, kind, alloc, size, coalesce(nfiles,0)::BIGINT, epoch(mtime)::BIGINT
        FROM \(src) \(whereSQL) ORDER BY \(order) LIMIT \(limit)
        """) { r in
        shown += 1
        let (path, kind, alloc, size, nfiles, mtime) = (r[0].str, r[1].str, r[2].int, r[3].int, r[4].int, r[5].int)
        if sink.json {
            var o: [String: Any] = ["path": path, "kind": kind, "alloc": alloc, "size": size, "mtime": mtime]
            if kind == "d" { o["nfiles"] = nfiles }
            sink.emit(o)
        } else {
            let tag = kind == "d" ? "D" : kind == "l" ? "L" : " "
            let extra = kind == "d" ? "/ (\(nfiles.formatted()) files)" : ""
            say("\(human(alloc).leftPad(8)) \(tag) \(fmtDate(mtime)) \(path)\(extra)")
        }
    }
    if shown == 0 { noResults() }
    if shown == limit {  // only count when the output may be truncated
        let total = Int(try db.rows("SELECT count(*)::BIGINT FROM \(src) \(whereSQL)")[0][0].int)
        moreNote(total - shown)
    }
}

// MARK: - status

func cmdStatus(_ argv: [String]) throws {
    let a = try Args(argv, commonSpec)
    let rg = findTool("rg")
    if sink.json {
        var o: [String: Any] = ["version": fsqVersion, "index": indexPath, "ripgrep": rg ?? NSNull()]
        if let m = readMeta() { o["meta"] = m }
        if let d = (try? FileManager.default.attributesOfItem(atPath: indexPath))?[.modificationDate] as? Date {
            o["age_seconds"] = Int(Date().timeIntervalSince(d))
        }
        sink.emit(o); return
    }
    _ = a
    say("gaut-fsq \(fsqVersion)")
    say("ripgrep: \(rg ?? "missing (required by grep and gitignore-aware tree/find)")")
    say("index:   \(indexPath)")
    if FileManager.default.fileExists(atPath: indexPath) {
        try indexBanner()
        if let m = readMeta() {
            say("last build: \(m["mode"] ?? "?") · scan \(m["scan_seconds"] ?? "?")s · total \(m["total_seconds"] ?? "?")s · unreadable \(m["unreadable"] ?? "?")")
        }
    } else {
        say("no index yet — run `gaut-fsq index`")
    }
    say("schedule: \(scheduleDescription())")
}

extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}
