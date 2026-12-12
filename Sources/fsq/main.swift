import Darwin
import Foundation

let usage = """
gaut-fsq \(fsqVersion) — fast file-system queries for people and coding agents (macOS)

LIVE (current state, one directory tree)
  gaut-fsq tree   [PATH] [-L 3] [-p REGEX] [-d] [-a] [-s name|size]   tree with sizes (gitignore-aware)
  gaut-fsq find   [REGEX] [PATH] [-t f|d] [-e EXT] [-p] [-a] [--abs] find by name
  gaut-fsq grep   REGEX [PATH] [-l] [-c] [-t TYPE] [-g GLOB] [-C N] [-F] [-a]   search contents (ripgrep)
  gaut-fsq du     [PATH] [-d DEPTH] [-F] [--count-links]                allocated bytes; hard-linked blocks counted once

INDEX (whole home folder, instant, as fresh as the last build)
  gaut-fsq locate [REGEX] [-u PATH] [-n] [-t f|d|l] [--min 100M] [-c 3d] [-s size|mtime|path]
  gaut-fsq big    [PATH] [-f | -d]                                     biggest children / files / dirs
  gaut-fsq index  [PATH...]                                            full rebuild, or refresh subtrees
  gaut-fsq status

INTEGRATION
  gaut-fsq mcp                                   MCP server on stdio (Claude Code, Codex, Cursor, …)
  gaut-fsq schedule install [--every 3h] | remove | status    periodic rebuild via launchd

Listing commands accept --limit N and --json (JSON lines).
Regexes use smart case: any uppercase letter makes them case-sensitive.
Env: FSQ_ROOTS (default $HOME, ':'-separated), FSQ_CACHE (default ~/.cache/fsq)
"""

let commands: [String: ([String]) throws -> Void] = [
    "tree": cmdTree, "find": cmdFind, "grep": cmdGrep, "du": cmdDu,
    "locate": cmdLocate, "big": cmdBig, "index": cmdIndex, "status": cmdStatus,
    "mcp": cmdMCP, "schedule": cmdSchedule,
]

signal(SIGPIPE, SIG_DFL)  // `gaut-fsq … | head` should just stop quietly
var argv = Array(CommandLine.arguments.dropFirst())
guard let cmd = argv.first, !["-h", "--help", "help"].contains(cmd) else { print(usage); exit(argv.isEmpty ? 2 : 0) }
if cmd == "--version" || cmd == "version" { print("gaut-fsq \(fsqVersion)"); exit(0) }
guard let run = commands[cmd] else {
    FileHandle.standardError.write(Data("gaut-fsq: unknown command '\(cmd)'\n\n\(usage)\n".utf8)); exit(2)
}
argv.removeFirst()
if argv.contains("-h") || argv.contains("--help") { print(usage); exit(0) }
sink.json = argv.contains("--json")
do {
    try run(argv)
} catch {
    FileHandle.standardError.write(Data("gaut-fsq: \(error)\n".utf8))
    exit(1)
}
