import Darwin
import Foundation
import FSQScan

enum CleanupRisk: String, CaseIterable {
    case candidate, review, busy, protected, unknown
}

struct CleanupAssessment {
    let risk: CleanupRisk
    let reason: String
}

/// A single, short-lived snapshot for a review pass. Capture again before acting.
/// Only absolute paths reported for the current user are kept, never process arguments.
struct CleanupProbe {
    private let openPaths: [String]

    static func capture(watchedRoot: String? = nil) throws -> CleanupProbe {
        let result = try CleanupCommand.run("/usr/sbin/lsof", ["-nP", "-F0atn", "-u", String(getuid())])
        guard result.status == 0 else { throw IndexError("사용 중인 파일을 확인할 수 없습니다.") }
        return try CleanupProbe(lsofOutput: result.output, watchedRoot:watchedRoot)
    }

    init(lsofOutput data: Data, watchedRoot: String? = nil) throws {
        // With -F0 the last record must end in NUL + newline. A partial snapshot
        // must never look like evidence that no process is using a directory.
        let incomplete = IndexError("열린 파일 목록이 불완전합니다.")
        guard data.suffix(2) == Data([0, 10]),
              let fields = String(data: data, encoding: .utf8) else {
            throw incomplete
        }
        var paths = Set<String>()
        var pid: pid_t?
        for record in fields.split(separator: "\n") {
            guard record.last == "\0" else { throw incomplete }
            if record.first == "p" {
                guard let id = pid_t(record.dropFirst().dropLast()), id > 0 else { throw incomplete }
                pid = id
                continue
            }
            let parts = record.split(separator: "\0")
            guard let pid, parts.first?.first == "f", let name = parts.last, name.first == "n" else {
                throw incomplete
            }
            if parts.first == "ferr" {
                // macOS lsof can report EINVAL when a process has no open file
                // descriptors. Accept that only when the kernel confirms it.
                var first = proc_fdinfo()
                errno = 0
                let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &first, Int32(MemoryLayout.size(ofValue: first)))
                guard bytes == 0 && (errno == 0 || errno == ESRCH) else { throw incomplete }
            } else if name.hasPrefix("n/") {
                let path = String(name.dropFirst())
                // macOS keeps a read descriptor on the watched root. When
                // that root is a Git project, counting our own watch would
                // mark every build below it busy. Keep all other handles.
                if pid == getpid(), let watchedRoot, Self.normalized(path) == Self.normalized(watchedRoot),
                   parts.contains("tDIR"), parts.contains("ar"), let field = parts.first,
                   Int(field.dropFirst()) != nil { continue }
                paths.insert(Self.normalized(path).lowercased() + "/")
            } else if parts.contains("tREG") || parts.contains("tDIR") {
                throw incomplete
            }
        }
        guard !paths.isEmpty else { throw IndexError("열린 파일 목록이 비어 있습니다.") }
        openPaths = paths.sorted()
    }

    // Only these macOS system aliases are permitted. Resolving an arbitrary
    // symlink before inspecting its components would hide a redirected target.
    private static func normalized(_ path: String) -> String {
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { return "/private" + path }
        return path
    }

    func isOpen(_ path: String) -> Bool {
        let path = Self.normalized(path).lowercased()
        let prefix = path.hasSuffix("/") ? path : path + "/"
        var low = 0, high = openPaths.count
        while low < high {
            let middle = (low + high) / 2
            if openPaths[middle] < prefix { low = middle + 1 } else { high = middle }
        }
        return low < openPaths.count && openPaths[low].hasPrefix(prefix)
    }

    func assess(path: String, project: String?, regenerable: Bool, modified: Date?,
                now: Date = Date()) -> CleanupAssessment {
        let path = Self.normalized(path)
        let project = project.map(Self.normalized)
        let home = Self.normalized(FileManager.default.homeDirectoryForCurrentUser.path)
        let temp = Self.normalized(FileManager.default.temporaryDirectory.path)
        let blocked = CleanupAssessment(risk: .protected, reason: "시스템 또는 사용자 데이터 보호 대상입니다.")
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              ["node_modules", ".build", "build", "target", ".next", ".gradle", "DerivedData"].contains(baseName(path)) || BuildOutput(path) != nil,
              path.hasPrefix(home + "/") || path.hasPrefix(temp + "/") || path.hasPrefix("/private/tmp/"),
              !parts.contains(where: { [".git", ".trash", ".ssh", ".gnupg", ".aws"].contains($0.lowercased()) ||
                  $0.lowercased().hasSuffix(".app") }),
              path != home, parentDir(path) != home,
              !path.lowercased().hasPrefix(home.lowercased() + "/library/") ||
                path == home + "/Library/Developer/Xcode/DerivedData"
        else { return blocked }
        if let project, project == "/" || project == home || !path.hasPrefix(project + "/") { return blocked }

        var cursor = ""
        var roots: [String] = []
        var live = stat()
        for component in parts {
            cursor += "/" + component
            guard lstat(cursor, &live) == 0 else {
                return .init(risk: .unknown, reason: "폴더가 사라졌거나 접근할 수 없습니다.")
            }
            guard live.st_mode & S_IFMT == S_IFDIR, live.st_flags & UInt32(SF_DATALESS) == 0 else {
                return .init(risk: .protected, reason: "실제 로컬 폴더가 아니거나 경로에 링크가 있습니다.")
            }
            var marker = stat()
            if lstat(cursor + "/.git", &marker) == 0 {
                guard cursor != path, marker.st_uid == getuid(),
                      [S_IFDIR, S_IFREG].contains(marker.st_mode & S_IFMT) else { return blocked }
                roots.append(cursor)
            } else if errno != ENOENT {
                return .init(risk: .unknown, reason: "Git 저장소 경계를 확인할 수 없습니다.")
            }
        }
        guard live.st_uid == getuid() else { return blocked }
        guard let allowed = CleanupAccess.shared.read(path, { access(path, R_OK | X_OK) == 0 }) else {
            return .init(risk:.unknown, reason:"폴더 접근 확인이 지연되어 정리에서 제외했습니다. macOS 접근 요청을 확인한 뒤 다시 검사하세요.")
        }
        guard allowed else { return blocked }
        if isOpen(project ?? path) || roots.contains(where: isOpen) {
            return .init(risk: .busy, reason: "현재 사용자의 프로세스가 이 프로젝트의 파일이나 폴더를 열고 있습니다.")
        }
        guard let modified, modified.timeIntervalSince1970 > 0 else {
            return .init(risk: .unknown, reason: "하위 항목의 수정 시각을 확인할 수 없습니다.")
        }
        guard let root = roots.last else {
            return .init(risk: .review, reason: "Git 저장소 밖에 있어 추적 여부를 확인할 수 없습니다.")
        }
        // On a Mac without developer tools /usr/bin/git can launch an installer.
        guard Self.hasDeveloperGit else {
            return .init(risk: .unknown, reason: "개발자 도구의 Git을 사용할 수 없어 추적 상태를 확인할 수 없습니다.")
        }
        do {
            // A nested project can also contain files tracked by an outer repo.
            // Worktrees use a .git file rather than a directory.
            for repo in roots.reversed() {
                let relative = String(path.dropFirst(repo.count + 1))
                let top = try git(repo, ["rev-parse", "--show-toplevel", "--verify", "--quiet", "HEAD"])
                let lines = String(decoding: top.output, as: UTF8.self).split(separator: "\n")
                guard lines.first == Substring(repo),
                      (top.status == 0 && lines.count == 2) || (top.status == 1 && lines.count == 1) else {
                    throw IndexError("Git 저장소 경로가 다릅니다.")
                }
                // Include HEAD to protect staged removals and a missing index.
                // An unborn branch only has the index.
                var list = ["ls-files", "--cached", "-z"]
                if top.status == 0 { list.append("--with-tree=" + String(lines[1])) }
                list.append(contentsOf: ["--", ":(literal,icase)" + relative])
                let tracked = try git(repo, list)
                guard tracked.status == 0 else { throw IndexError("Git 색인을 읽을 수 없습니다.") }
                if !tracked.output.isEmpty {
                    return .init(risk: .protected, reason: "폴더에 Git이 추적하는 항목이 있습니다.")
                }
            }
            guard project != nil, regenerable else {
                return .init(risk: .review, reason: "프로젝트의 재생성 가능한 폴더인지 확인해야 합니다.")
            }
            let relative = String(path.dropFirst(root.count + 1))
            let ignored = try git(root, ["check-ignore", "--quiet", "--", "./" + relative])
            if ignored.status == 1 {
                return .init(risk: .review, reason: "Git에서 무시하도록 설정한 폴더가 아닙니다.")
            }
            guard ignored.status == 0 else { throw IndexError("Git 무시 규칙을 확인할 수 없습니다.") }
        } catch {
            return .init(risk: .unknown, reason: "Git 추적 상태나 무시 규칙을 확인할 수 없습니다.")
        }

        let directoryDate = Date(timeIntervalSince1970: TimeInterval(live.st_mtimespec.tv_sec))
        guard now.timeIntervalSince(max(modified, directoryDate)) >= 86_400 else {
            return .init(risk: .review, reason: "최근 24시간 안에 변경된 항목이 있습니다.")
        }
        return .init(risk: .candidate, reason: "Git에서 무시한 빌드·의존성 폴더로 최근 변경과 열린 파일이 확인되지 않았습니다.")
    }

    private static let hasDeveloperGit: Bool = {
        guard let result = try? CleanupCommand.run("/usr/bin/xcode-select", ["-p"]), result.status == 0,
              let path = String(data:result.output, encoding:.utf8)?.trimmingCharacters(in:.newlines),
              path.hasPrefix("/") else { return false }
        return FileManager.default.isExecutableFile(atPath:path + "/usr/bin/git")
    }()

    private func git(_ root: String, _ arguments: [String]) throws -> (status: Int32, output: Data) {
        try CleanupCommand.run("/usr/bin/git", [
            "--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
            "-c", "core.untrackedCache=false", "-c", "core.excludesFile=/dev/null",
            "-C", root
        ] + arguments, timeout: 2, limit: 1024 * 1024)
    }
}

/// Run system tools directly with bounded pipes and no inherited Git settings.
/// Warnings on stderr can mean a partial result. Never log or display raw output.
enum CleanupCommand {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 5,
                    limit: Int = 16 * 1024 * 1024) throws -> (status: Int32, output: Data) {
        try Task.checkCancellation()
        let failure = IndexError("시스템 도구에서 완전한 결과를 받지 못했습니다.")
        let process = Process()
        let stdout = Pipe(), stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "LC_ALL": "en_US.UTF-8", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        let deadline = DispatchTime.now() + timeout
        try process.run()
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }
        var descriptors = [stdout, stderr].map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var output = Data()
        while descriptors.contains(where: { $0.fd >= 0 }) {
            try Task.checkCancellation()
            guard DispatchTime.now() < deadline else { throw failure }
            let ready = poll(&descriptors, 2, 50)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw failure }
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let count = read(descriptors[index].fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count == 0 { descriptors[index].fd = -1; continue }
                guard count > 0, index == 0, count <= limit - output.count else { throw failure }
                output.append(buffer, count: count)
            }
        }
        guard done.wait(timeout: deadline) == .success, process.terminationReason == .exit else { throw failure }
        return (process.terminationStatus, output)
    }
}
