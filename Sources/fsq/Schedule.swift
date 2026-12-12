import Foundation

/// Periodic full index rebuild via a per-user launchd agent (no root, no daemon in between runs).
private let label = "io.github.fsq.index"
private var plistPath: String { home + "/Library/LaunchAgents/\(label).plist" }

func scheduleDescription() -> String {
    guard let d = FileManager.default.contents(atPath: plistPath),
          let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any],
          let every = p["StartInterval"] as? Int
    else { return "not installed (`gaut-fsq schedule install --every 3h`)" }
    return "every \(every / 3600 > 0 ? "\(every / 3600)h" : "\(every / 60)m") via launchd (\(plistPath))"
}

func cmdSchedule(_ argv: [String]) throws {
    let a = try Args(argv, commonSpec.merging(["--every": "every="]) { x, _ in x })
    let uid = getuid()
    switch a.pos.first ?? "status" {
    case "install":
        let secs = try parseAge(a.str("every") ?? "3h")
        guard secs >= 900 else { throw FsqError("--every must be at least 15 minutes") }
        let exe = absPath(CommandLine.arguments[0].contains("/") ? CommandLine.arguments[0] : (findTool(CommandLine.arguments[0]) ?? CommandLine.arguments[0]))
        try FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
        var envVars: [String: String] = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        for k in ["FSQ_ROOTS", "FSQ_CACHE", "FSQ_MEMORY_LIMIT"] { if let v = env[k] { envVars[k] = v } }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe, "index", "--quiet"],
            "StartInterval": Int(secs),
            "RunAtLoad": true,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "Nice": 10,
            "EnvironmentVariables": envVars,
            "StandardOutPath": cacheDir + "/schedule.log",
            "StandardErrorPath": cacheDir + "/schedule.log",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        _ = try? runTool("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"]) { _ in true }
        try data.write(to: URL(fileURLWithPath: plistPath))
        let r = try runTool("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath]) { _ in true }
        guard r.status == 0 else { throw FsqError("launchctl bootstrap failed: \(r.stderr)") }
        say("installed: full rebuild every \(a.str("every") ?? "3h") (and now) → \(plistPath)")
        say("binary: \(exe)  (re-run this after moving the binary)")
        say("note: grant Full Disk Access to this binary to also index protected folders (Mail, Safari, …)")
    case "remove", "uninstall":
        _ = try? runTool("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"]) { _ in true }
        try? FileManager.default.removeItem(atPath: plistPath)
        say("removed \(label)")
    case "status":
        say(scheduleDescription())
    case let x:
        throw FsqError("usage: gaut-fsq schedule install [--every 3h] | remove | status   (got \(x))")
    }
}
