import FSQScan
import Foundation

/// MCP server over stdio (newline-delimited JSON-RPC 2.0). Each tool maps onto the same code path as
/// the CLI command, with output captured into the tool result. `gaut-fsq mcp` is what MCP clients launch.

private struct Tool {
    let name: String
    let description: String
    let props: [String: [String: Any]]
    let required: [String]
    let argv: ([String: Any]) -> [String]
    let run: ([String]) throws -> Void
}

private func s(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
private func i(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
private func b(_ d: String) -> [String: Any] { ["type": "boolean", "description": d] }
private func e(_ d: String, _ v: [String]) -> [String: Any] { ["type": "string", "enum": v, "description": d] }

/// Builds argv from tool arguments: positional keys in order, then flags/options.
private func build(_ x: [String: Any], pos: [String], opts: [String: String], flags: [String: String]) -> [String] {
    var out: [String] = []
    for k in pos { if let v = x[k] { out.append("\(v)") } else { break } }
    for (k, o) in opts.sorted(by: { $0.key < $1.key }) { if let v = x[k] { out += [o, "\(v)"] } }
    for (k, f) in flags.sorted(by: { $0.key < $1.key }) where (x[k] as? Bool) == true { out.append(f) }
    return out
}

private let tools: [Tool] = [
    Tool(name: "fsq_locate",
         description: "Regex search over paths under the indexed roots (default: the whole home folder), from a prebuilt index. Use it to find files anywhere when you don't know the directory, or with min_size/sort=size to find what uses disk space. Results reflect the last index build (age shown in the first line); for the current state of one project prefer fsq_find. Directories carry recursive totals.",
         props: ["pattern": s("Regex matched against the full path (or the name with name_only). Smart case: any uppercase → case-sensitive. Omit to match everything."),
                 "under": s("Restrict to this subtree (absolute or ~ path)."),
                 "name_only": b("Match the file/dir name instead of the full path."),
                 "type": e("Entry type", ["f", "d", "l"]),
                 "min_size": s("Minimum allocated size, e.g. 100M, 1.5G"),
                 "changed_within": s("Modified within: 2h, 3d, 2w, 1m"),
                 "sort": e("Order (default size)", ["size", "mtime", "path"]),
                 "limit": i("Max rows (default 50)")],
         required: [],
         argv: { build($0, pos: ["pattern"], opts: ["under": "--under", "type": "--type", "min_size": "--min", "changed_within": "--changed", "sort": "--sort", "limit": "--limit"], flags: ["name_only": "--name"]) },
         run: cmdLocate),
    Tool(name: "fsq_big",
         description: "What uses allocated bytes under a path (hard links count once per path), from the index: its immediate children by recursive size (like du -d1), or the biggest files / directories anywhere below it.",
         props: ["path": s("Directory (default: home)."),
                 "mode": e("children (default), files, or dirs", ["children", "files", "dirs"]),
                 "limit": i("Max rows (default 25)")],
         required: [],
         argv: { x in
             var a = build(x, pos: ["path"], opts: ["limit": "--limit"], flags: [:])
             if let m = x["mode"] as? String, m == "files" || m == "dirs" { a.append("--\(m)") }
             return a
         },
         run: cmdBig),
    Tool(name: "fsq_tree",
         description: "Live directory tree of a project with sizes. Gitignore-aware and hides dotfiles by default (all=true for everything). Large directories are collapsed to keep output small. Use to understand a codebase's layout.",
         props: ["path": s("Root directory (default: current directory)."),
                 "depth": i("Max depth (default 3; unlimited when pattern is set)"),
                 "pattern": s("Regex on names; keeps matching entries and their ancestors."),
                 "dirs_only": b("Directories only."),
                 "all": b("Include hidden and gitignored files."),
                 "sort": e("Child order (default name)", ["name", "size"]),
                 "limit": i("Max lines (default 300)")],
         required: [],
         argv: { build($0, pos: ["path"], opts: ["depth": "--depth", "pattern": "--pattern", "sort": "--sort", "limit": "--limit"], flags: ["dirs_only": "--dirs", "all": "--all"]) },
         run: cmdTree),
    Tool(name: "fsq_find",
         description: "Live search for files/directories by name regex inside one directory tree (current state, gitignore-aware unless all=true).",
         props: ["pattern": s("Regex on the name (or the relative path with full_path). Smart case."),
                 "path": s("Directory to search (default: current directory)."),
                 "type": e("f = files, d = directories", ["f", "d"]),
                 "ext": s("File extension, e.g. ts"),
                 "full_path": b("Match against the relative path, not just the name."),
                 "all": b("Include hidden and gitignored files."),
                 "absolute": b("Print absolute paths."),
                 "limit": i("Max results (default 200)")],
         required: [],
         argv: { x in
             var a: [String] = [(x["pattern"] as? String) ?? ".", (x["path"] as? String) ?? "."]
             a += build(x, pos: [], opts: ["type": "--type", "ext": "--ext", "limit": "--limit"], flags: ["full_path": "--full-path", "all": "--all", "absolute": "--abs"])
             return a
         },
         run: cmdFind),
    Tool(name: "fsq_grep",
         description: "Regex search inside file contents (ripgrep): gitignore-aware, smart case, long lines trimmed, output capped.",
         props: ["pattern": s("Regex (Rust syntax), or a literal with fixed=true."),
                 "path": s("File or directory (default: current directory)."),
                 "files_only": b("Only list matching file names."),
                 "count": b("Match count per file."),
                 "type": s("ripgrep file type, e.g. ts, py, java, kotlin"),
                 "glob": s("Include/exclude glob, e.g. '*.kt' or '!**/test/**'"),
                 "context": i("Lines of context around each match"),
                 "multiline": b("Allow matches across lines."),
                 "per_file": i("Max matches per file"),
                 "fixed": b("Treat pattern as a literal string."),
                 "all": b("Include hidden and gitignored files."),
                 "limit": i("Max output lines (default 200)")],
         required: ["pattern"],
         argv: { build($0, pos: ["pattern", "path"], opts: ["type": "--type", "glob": "--glob", "context": "--context", "per_file": "--per-file", "limit": "--limit"], flags: ["files_only": "--files", "count": "--count", "multiline": "--multiline", "fixed": "--fixed", "all": "--all"]) },
         run: cmdGrep),
    Tool(name: "fsq_du",
         description: "Live allocated bytes by path, including hidden and ignored entries. Hard-linked blocks count once per device and inode. Children sorted by size, optionally several levels deep, or the biggest files. For the whole home folder prefer fsq_big.",
         props: ["path": s("Directory (default: current directory)."),
                 "depth": i("Levels to show (default 1)"),
                 "files": b("Show the biggest files instead of the breakdown."),
                 "limit": i("Max rows (default 25)")],
         required: [],
         argv: { build($0, pos: ["path"], opts: ["depth": "--depth", "limit": "--limit"], flags: ["files": "--files"]) },
         run: cmdDu),
    Tool(name: "fsq_index",
         description: "Refresh the index. With paths: rescan just those subtrees — do this after creating/deleting many files so fsq_locate/fsq_big see them. Without paths: full rebuild.",
         props: ["paths": ["type": "array", "items": ["type": "string"], "description": "Subtrees to refresh (inside the indexed roots)."]],
         required: [],
         argv: { x in (x["paths"] as? [Any])?.map { "\($0)" } ?? [] },
         run: cmdIndex),
    Tool(name: "fsq_status",
         description: "Index age, size and configuration; whether ripgrep is available.",
         props: [:], required: [], argv: { _ in [] }, run: cmdStatus),
]

func cmdMCP(_ argv: [String]) throws {
    _ = try Args(argv, [:])
    setvbuf(stdout, nil, _IOLBF, 0)
    func send(_ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]) else { return }
        FileHandle.standardOutput.write(d)
        FileHandle.standardOutput.write(Data([10]))
    }
    while let line = readLine(strippingNewline: true) {
        guard !line.isEmpty, let d = line.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
        let id = msg["id"]
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        guard let id else { continue }  // notifications (e.g. notifications/initialized) need no reply
        switch method {
        case "initialize":
            send(["jsonrpc": "2.0", "id": id, "result": [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "fsq", "version": fsqVersion],
                "instructions": "Fast file-system queries. fsq_locate/fsq_big answer from a prebuilt index of the whole home folder (snapshot as of the last build). fsq_tree/fsq_find/fsq_grep/fsq_du read the disk live. After creating or deleting many files, call fsq_index with those paths.",
            ]])
        case "ping":
            send(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
        case "tools/list":
            send(["jsonrpc": "2.0", "id": id, "result": ["tools": tools.map { t in
                ["name": t.name, "description": t.description,
                 "inputSchema": ["type": "object", "properties": t.props, "required": t.required]] as [String: Any]
            }]])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard let t = tools.first(where: { $0.name == name }) else {
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "unknown tool \(name)"]]); continue
            }
            let args = t.argv(params["arguments"] as? [String: Any] ?? [:])
            sink.capture = true; sink.buf = ""; sink.json = false
            var isError = false
            do { try t.run(args) } catch { sink.out("error: \(error)"); isError = true }
            sink.capture = false
            send(["jsonrpc": "2.0", "id": id, "result": [
                "content": [["type": "text", "text": sink.buf.isEmpty ? "(no output)" : sink.buf]], "isError": isError,
            ]])
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found: \(method)"]])
        }
    }
}
