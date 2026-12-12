import FSQScan
import Darwin
import Foundation

let fsqVersion = "0.1.0"

struct FsqError: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { description = m }
}

// MARK: - Output sink (stdout for CLI, buffer for MCP)

final class Sink {
    var capture = false
    var buf = ""
    var json = false

    func out(_ s: String) {
        if capture { buf += s; buf += "\n" } else { print(s) }
    }

    func err(_ s: String) {
        if capture { buf += s; buf += "\n" } else { FileHandle.standardError.write(Data((s + "\n").utf8)) }
    }

    func emit(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return }
        out(s)
    }
}

let sink = Sink()
func say(_ s: String) { sink.out(s) }
func warn(_ s: String) { sink.err(s) }

/// Footer shown when output was cut, so the agent knows results are partial.
func moreNote(_ hidden: Int, unit: String = "matches") {
    guard hidden > 0 else { return }
    if sink.json { sink.emit(["truncated": hidden]) } else { say("… \(hidden.formatted()) more \(unit) (raise --limit or narrow the query)") }
}

func noResults() {
    if !sink.json { say("(no results)") }
}

// MARK: - Formatting

func human(_ n: Int64) -> String {
    var v = Double(n)
    for u in ["B", "K", "M", "G", "T"] {
        if abs(v) < 1024 || u == "T" { return u == "B" ? "\(Int(v))B" : String(format: "%.1f%@", v, u) }
        v /= 1024
    }
    return "\(n)B"
}

func parseSize(_ s: String) throws -> Int64 {
    let t = s.trimmingCharacters(in: .whitespaces).lowercased()
    let units: [Character: Int64] = ["k": 1 << 10, "m": 1 << 20, "g": 1 << 30, "t": 1 << 40]
    var num = t
    var mult: Int64 = 1
    for suf in ["ib", "b"] where num.hasSuffix(suf) && num.count > suf.count { num.removeLast(suf.count) }
    if let last = num.last, let m = units[last] { mult = m; num.removeLast() }
    guard let v = Double(num) else { throw FsqError("bad size: \(s) (examples: 500K, 100M, 1.5G)") }
    return Int64(v * Double(mult))
}

/// "2h" / "3d" / "2w" / "1m" → seconds
func parseAge(_ s: String) throws -> Int64 {
    guard let u = s.last, let n = Int64(s.dropLast()), let mult = ["h": 3600, "d": 86400, "w": 604_800, "m": 2_592_000][String(u)]
    else { throw FsqError("bad age: \(s) (examples: 2h, 3d, 2w, 1m)") }
    return n * Int64(mult)
}

func fmtDate(_ epoch: Int64) -> String {
    var t = time_t(epoch)
    var tmv = tm()
    localtime_r(&t, &tmv)
    return String(format: "%04d-%02d-%02d", tmv.tm_year + 1900, tmv.tm_mon + 1, tmv.tm_mday)
}

func fmtAge(_ secs: Double) -> String {
    secs < 3600 ? "\(Int(secs / 60))m" : secs < 172_800 ? String(format: "%.1fh", secs / 3600) : "\(Int(secs / 86400))d"
}

/// fd/rg-style smart case: any uppercase letter → case-sensitive.
func smartCaseSensitive(_ p: String) -> Bool { p.contains { $0.isUppercase } }

func sqlLit(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }

// MARK: - Paths

let home = NSHomeDirectory()

func expandTilde(_ p: String) -> String {
    p == "~" ? home : p.hasPrefix("~/") ? home + p.dropFirst(1) : p
}

/// Absolute, normalized path. Resolves symlinks (e.g. /tmp → /private/tmp) when the path exists,
/// so it matches what the scanner records.
func absPath(_ p: String) -> String {
    let e = expandTilde(p)
    let a = e.hasPrefix("/") ? e : FileManager.default.currentDirectoryPath + "/" + e
    if let r = realpath(a, nil) { defer { free(r) }; return String(cString: r) }
    let s = (a as NSString).standardizingPath
    return s.count > 1 && s.hasSuffix("/") ? String(s.dropLast()) : s
}

func isUnder(_ p: String, _ root: String) -> Bool { root == "/" ? p.hasPrefix("/") : p.hasPrefix(root + "/") }

// MARK: - Config

let env = ProcessInfo.processInfo.environment
let cacheDir = env["FSQ_CACHE"].map(expandTilde) ?? home + "/.cache/fsq"
let indexPath = cacheDir + "/index.parquet"
let metaPath = cacheDir + "/index.json"
let configuredRoots: [String] = (env["FSQ_ROOTS"] ?? home).split(separator: ":").map { absPath(String($0)) }

// MARK: - Arguments

/// Minimal option parser: `-x VALUE`, `--long VALUE`, `--long=VALUE`, boolean flags, `--` terminator.
struct Args {
    var pos: [String] = []
    var vals: [String: String] = [:]
    var flags: Set<String> = []

    /// spec: option spelling → canonical name. Canonical names ending in "=" take a value.
    init(_ argv: [String], _ spec: [String: String]) throws {
        var i = 0
        var onlyPos = false
        while i < argv.count {
            let a = argv[i]
            i += 1
            if onlyPos || a == "-" || !a.hasPrefix("-") || Double(a) != nil { pos.append(a); continue }
            if a == "--" { onlyPos = true; continue }
            var key = a
            var inline: String?
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") { key = String(a[..<eq]); inline = String(a[a.index(after: eq)...]) }
            guard let canon = spec[key] else {
                let known = spec.keys.filter { $0.hasPrefix("--") }.sorted().joined(separator: " ")
                throw FsqError("unknown option \(key). Options: \(known)")
            }
            if canon.hasSuffix("=") {
                let name = String(canon.dropLast())
                if let v = inline { vals[name] = v } else if i < argv.count { vals[name] = argv[i]; i += 1 } else { throw FsqError("\(key) needs a value") }
            } else {
                flags.insert(canon)
            }
        }
    }

    func has(_ k: String) -> Bool { flags.contains(k) }
    func str(_ k: String) -> String? { vals[k] }
    func int(_ k: String, _ d: Int) throws -> Int {
        guard let s = vals[k] else { return d }
        guard let v = Int(s), v >= 0 else { throw FsqError("--\(k) expects a non-negative integer, got \(s)") }
        return v
    }
}

/// Options every command accepts.
let commonSpec: [String: String] = ["--json": "json", "--limit": "limit=", "-h": "help", "--help": "help"]
