import CryptoKit
import Darwin
import Foundation
import FSQScan
import SwiftUI

struct DuplicateFile: Identifiable, Hashable {
    let path: String
    let size: Int64
    var id: String { path }
}

struct DuplicateGroup: Identifiable {
    let digest: String
    let size: Int64
    let files: [DuplicateFile]
    var id: String { digest }
}

struct DuplicateReport {
    let groups: [DuplicateGroup]
    let filesChecked: Int
    let skipped: Int
    let truncated: Bool
}

private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: timespec
    let changed: timespec
    init(_ st: stat) {
        device = st.st_dev; inode = st.st_ino; size = st.st_size
        modified = st.st_mtimespec; changed = st.st_ctimespec
    }
    static func == (a: Self, b: Self) -> Bool {
        a.device == b.device && a.inode == b.inode && a.size == b.size &&
        a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec &&
        a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
    }
}

private struct Candidate { let path: String; let size: Int64; let device: Int64; let inode: Int64 }

enum DuplicateFinder {
    static let maxFiles = 30_000
    static let maxGroups = 1_000

    static func find(index: DiskIndex, scope: String, cancelled: @escaping () -> Bool,
                     progress: (String) -> Void) throws -> DuplicateReport {
        guard !cancelled() else { throw CancellationError() }
        guard DiskIndex.contained(scope, in: index.root) else {
            throw IndexError("현재 폴더가 저장한 색인 범위에 없습니다. 먼저 폴더를 갱신하세요.")
        }
        let db = try Database(index.url, write: false)
        let cancellation = DatabaseCancellation(db, cancelled)
        defer { cancellation.stop() }
        let scopeID = try index.node(scope, in: db)
        guard let scopeID else { throw IndexError("현재 폴더가 저장한 색인 범위에 없습니다. 먼저 폴더를 갱신하세요.") }
        let scopeNode = try Statement(db, "SELECT kind,dev,ino FROM node WHERE id=?")
        scopeNode.bind(1, scopeID)
        guard try scopeNode.next(), scopeNode.int(0) == Int64(kindDir) else {
            throw IndexError("현재 폴더가 저장한 색인 범위에 없습니다. 먼저 폴더를 갱신하세요.")
        }
        let scopeDevice = scopeNode.int(1), scopeInode = scopeNode.int(2)
        scopeNode.reset()
        // Open each path component without following symlinks. All subsequent access
        // is descriptor-relative and must still match the indexed root and scope.
        let currentIndex = try DiskIndex(root: URL(fileURLWithPath: index.root), directory: index.directory)
        guard currentIndex.url == index.url else {
            throw IndexError("시작 폴더가 색인 이후 변경되었습니다. 다시 갱신하세요.")
        }
        let oldPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        guard oldPolicy >= 0,
              setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw IndexError("클라우드 파일 자동 내려받기를 막을 수 없어 검사를 중단했습니다.")
        }
        defer { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, oldPolicy) }
        let rootFD = try openDirectoryChain(index.root)
        defer { _ = close(rootFD) }
        var scopeInfo = stat()
        guard fstat(rootFD, &scopeInfo) == 0, scopeInfo.st_mode & S_IFMT == S_IFDIR else {
            throw IndexError("시작 폴더가 색인 이후 변경되었습니다. 다시 갱신하세요.")
        }
        let relative = String(scope.dropFirst(index.root.count)).split(separator: "/").map(String.init)
        let scopeFD = try descend(rootFD, components: relative)
        defer { _ = close(scopeFD) }
        guard fstat(scopeFD, &scopeInfo) == 0, scopeInfo.st_mode & S_IFMT == S_IFDIR,
              scopeInode == 0 || (Int64(scopeInfo.st_dev) == scopeDevice && Int64(bitPattern: scopeInfo.st_ino) == scopeInode) else {
            throw IndexError("현재 폴더가 색인 이후 변경되었습니다. 다시 갱신하세요.")
        }

        var candidates: [Candidate] = []
        var skipped = 0
        let query = try Statement(db, """
        WITH RECURSIVE tree(id,relative,kind,dev,ino) AS (
          SELECT id,'',kind,dev,ino FROM node WHERE id=?
          UNION ALL
          SELECT n.id, CASE WHEN tree.relative='' THEN n.name ELSE tree.relative || '/' || n.name END,
                 n.kind,n.dev,n.ino FROM node n JOIN tree ON n.parent=tree.id
        )
        SELECT relative,dev,ino FROM tree WHERE kind=? LIMIT ?
        """)
        query.bind(1, scopeID); query.bind(2, Int64(kindFile)); query.bind(3, Int64(maxFiles + 1))
        var truncated = false
        var examined = 0
        while try query.next() {
            if cancelled() { throw CancellationError() }
            if examined == maxFiles { truncated = true; break }
            examined += 1
            let relativePath = query.text(0)
            guard !relativePath.isEmpty else { continue }
            let components = relativePath.split(separator: "/").map(String.init)
            guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  let name = components.last else { skipped += 1; continue }
            let parent: Int32
            do { parent = try descend(scopeFD, components: Array(components.dropLast())) }
            catch { skipped += 1; continue }
            var live = stat()
            let status = fstatat(parent, name, &live, AT_SYMLINK_NOFOLLOW)
            _ = close(parent)
            if status != 0 || live.st_mode & S_IFMT != S_IFREG || live.st_nlink != 1 ||
                (live.st_flags & UInt32(SF_DATALESS)) != 0 || live.st_size <= 0 ||
                Int64(live.st_dev) != query.int(1) || Int64(bitPattern: live.st_ino) != query.int(2) {
                skipped += 1; continue
            }
            let path = scope == "/" ? "/" + relativePath : scope + "/" + relativePath
            candidates.append(Candidate(path: path, size: Int64(live.st_size), device: query.int(1), inode: query.int(2)))
            if candidates.count % 500 == 0 { progress("색인 항목 확인 · \(candidates.count.formatted())개") }
        }
        query.reset()

        let bySize = Dictionary(grouping: candidates, by: \.size).filter { $0.value.count > 1 }
        let toHash = bySize.values.reduce(0) { $0 + $1.count }
        var processed = 0
        var checked = 0
        var groups = [String: [DuplicateFile]]()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        for sameSize in bySize.values {
            for candidate in sameSize {
                if cancelled() { throw CancellationError() }
                do {
                    let digest = try hash(candidate, rootFD: scopeFD, root: scope, buffer: &buffer, cancelled: cancelled)
                    groups[digest, default: []].append(DuplicateFile(path: candidate.path, size: candidate.size))
                    checked += 1
                } catch is CancellationError { throw CancellationError() }
                catch { skipped += 1 }
                processed += 1
                if processed % 16 == 0 || processed == toHash {
                    progress("파일 내용 확인 · \(processed.formatted()) / \(toHash.formatted())")
                }
            }
        }
        let duplicates = groups.compactMap { digest, files -> DuplicateGroup? in
            guard files.count > 1 else { return nil }
            let ordered = files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            return DuplicateGroup(digest: digest, size: ordered[0].size, files: ordered)
        }
        let sorted = duplicates.sorted { $0.size > $1.size }
        return DuplicateReport(groups: Array(sorted.prefix(maxGroups)), filesChecked: checked, skipped: skipped,
                              truncated: truncated || sorted.count > maxGroups)
    }

    // Shared path opener is also used at hash time, revalidating every directory
    // and the candidate against the live filesystem immediately before reading.
    private static func openDirectoryChain(_ path: String) throws -> Int32 {
        let fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw IndexError("시작 폴더를 열 수 없습니다.") }
        let resolved = realpath(path, nil)
        guard let resolved else { _ = close(fd); throw IndexError("시작 폴더를 열 수 없습니다.") }
        let canonical = String(cString: resolved)
        free(resolved)
        return try descend(fd, components: canonical.split(separator: "/").map(String.init), closeBase: true)
    }

    private static func descend(_ base: Int32, components: [String], closeBase: Bool = false) throws -> Int32 {
        var current = closeBase ? base : dup(base)
        guard current >= 0 else { throw IndexError("폴더를 열 수 없습니다.") }
        for component in components {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            _ = close(current)
            guard next >= 0 else { throw IndexError("폴더 경로가 변경되었거나 접근할 수 없습니다.") }
            current = next
        }
        return current
    }

    private static func hash(_ candidate: Candidate, rootFD: Int32, root: String,
                             buffer: inout [UInt8], cancelled: () -> Bool) throws -> String {
        var components = String(candidate.path.dropFirst(root.count)).split(separator: "/").map(String.init)
        guard let file = components.popLast() else { throw IndexError("파일 경로가 올바르지 않습니다.") }
        let parent = try descend(rootFD, components: components)
        defer { _ = close(parent) }
        let fd = openat(parent, file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw IndexError("파일을 열 수 없습니다.") }
        defer { _ = close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, (before.st_flags & UInt32(SF_DATALESS)) == 0,
              before.st_size == off_t(candidate.size), Int64(before.st_dev) == candidate.device,
              Int64(bitPattern: before.st_ino) == candidate.inode else { throw IndexError("파일이 변경되었습니다.") }
        let identity = FileIdentity(before)
        var hasher = SHA256()
        while true {
            if cancelled() { throw CancellationError() }
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw IndexError("파일을 읽을 수 없습니다.") }
            buffer.withUnsafeBytes { bytes in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes.prefix(count)))
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, FileIdentity(after) == identity else { throw IndexError("읽는 동안 파일이 변경되었습니다.") }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

}

@MainActor
private final class DuplicateModel: ObservableObject {
    @Published var report: DuplicateReport?
    @Published var status = ""
    @Published var error: String?
    @Published var running = false
    private let cancellation = DuplicateCancellation()
    func start(index: DiskIndex, scope: String) {
        guard !running else { return }
        running = true; report = nil; error = nil; status = "폴더를 확인하는 중"
        cancellation.reset()
        let cancellation = self.cancellation
        DispatchQueue.global(qos: .utility).async {
            do {
                let result = try DuplicateFinder.find(index: index, scope: scope, cancelled: { [cancellation] in
                    cancellation.isCancelled
                }, progress: { [weak self] text in DispatchQueue.main.async { self?.status = text } })
                DispatchQueue.main.async { self.running = false; self.report = result; self.status = "검사 완료" }
            } catch {
                DispatchQueue.main.async { self.running = false; self.error = error is CancellationError ? nil : error.localizedDescription; self.status = error is CancellationError ? "검사를 취소했습니다" : "검사를 완료하지 못했습니다" }
            }
        }
    }
    func cancel() { cancellation.cancel() }
}

private final class DuplicateCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func reset() { lock.lock(); stopped = false; lock.unlock() }
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
}

struct DuplicateView: View {
    let index: DiskIndex
    let scope: String
    let onReveal: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = DuplicateModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text("중복 파일 찾기").font(.title2.weight(.semibold)); Spacer() }
                .padding(20)
            Divider()
            Text(verbatim: scope).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled).padding(.horizontal, 20).padding(.top, 14)
            Text("현재 폴더 아래 색인된 일반 파일의 실제 내용(SHA-256)을 비교합니다. 빈 파일, 하드 링크, 심볼릭 링크, 클라우드 내려받기가 필요한 파일과 읽을 수 없는 파일은 제외합니다. 삭제는 하지 않습니다.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.top, 6)
            Text("검사는 최대 \(DuplicateFinder.maxFiles.formatted())개 파일, 결과는 \(DuplicateFinder.maxGroups.formatted())개 그룹까지 표시합니다.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.top, 4)
            if model.running { ProgressView(model.status).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let error = model.error {
                VStack(spacing: 10) { Text(error).foregroundStyle(.red); Button("다시 검사") { model.start(index: index, scope: scope) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            else if let report = model.report {
                if report.truncated {
                    Text("검사 또는 표시 한도에 도달했습니다. 더 작은 폴더를 열어 다시 검사해 주세요.")
                        .font(.caption).foregroundStyle(.orange).padding(.horizontal, 20).padding(.top, 10)
                }
                if report.groups.isEmpty {
                    Text("확인한 파일에서 중복을 찾지 못했습니다.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(report.groups) { group in
                            Section { ForEach(group.files) { file in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: file.path).lineLimit(2).textSelection(.enabled)
                                        Text(byteText(file.size)).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 6)
                                    Button("지도에서 보기") { dismiss(); onReveal(file.path) }
                                }.padding(.vertical, 3)
                            } } header: { Text("같은 내용 · \(byteText(group.size)) · \(group.files.count)개") }
                        }
                    }.listStyle(.inset)
                }
                Text("내용을 비교한 파일 \(report.filesChecked.formatted())개 · 제외/읽기 실패 \(report.skipped.formatted())개")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.vertical, 8)
            } else {
                VStack(spacing: 10) {
                    Text("검사할 범위를 확인한 뒤 시작하세요.").foregroundStyle(.secondary)
                    Button("중복 검사 시작") { model.start(index: index, scope: scope) }.keyboardShortcut(.defaultAction)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Spacer()
                if model.running {
                    Button("취소") { model.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }.padding(16)
        }.frame(width: 720, height: 570)
            .onDisappear { model.cancel() }
    }
}
