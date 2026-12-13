import Darwin
import Foundation

struct IndexLibraryItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let path: String?
    let updated: Date?
    let bytes: Int64
    let isActive: Bool
}

enum IndexLibraryError: LocalizedError {
    case unsafeDirectory, unsafeIndex, activeIndex, missingIndex

    var errorDescription: String? {
        switch self {
        case .unsafeDirectory: return "색인 폴더가 안전한 실제 폴더가 아닙니다."
        case .unsafeIndex: return "앱이 만든 색인 파일만 정리할 수 있습니다."
        case .activeIndex: return "현재 사용 중인 색인은 정리할 수 없습니다."
        case .missingIndex: return "색인 파일이 이미 사라졌습니다. 목록을 새로 고쳐 주세요."
        }
    }
}

enum IndexLibrary {
    private static let suffixes = ["", "-wal", "-shm", "-journal", CleanupHistory.suffix]

    static func load(directory: URL, active: DiskIndex?) throws -> [IndexLibraryItem] {
        if !FileManager.default.fileExists(atPath: directory.path) { return [] }
        let dir = try validatedDirectory(directory)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        var items: [IndexLibraryItem] = []
        for name in names where isDatabaseName(name) {
            let url = dir.appendingPathComponent(name)
            guard regularFile(url) else { continue }
            guard isIndexDatabase(url) else { continue }
            let stem = String(name.dropLast(".sqlite".count))
            let activeMatch = active.map { sameFileURL($0.url, url) } ?? false
            let sidecars = suffixes.dropFirst().compactMap { sidecar in
                let candidate = dir.appendingPathComponent(stem + ".sqlite" + sidecar)
                return regularFile(candidate) ? candidate : nil
            }
            var size: Int64 = fileSize(url)
            for sidecar in sidecars { size += fileSize(sidecar) }
            let metadata = readMetadata(url)
            let path = metadata.path ?? (activeMatch ? active?.root : nil)
            items.append(IndexLibraryItem(id: stem, url: url, path: path,
                                          updated: metadata.updated, bytes: size, isActive: activeMatch))
        }
        return items.sorted {
            switch ($0.updated, $1.updated) {
            case let (a?, b?): return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.id < $1.id
            }
        }
    }

    static func remove(_ item: IndexLibraryItem, directory: URL, active: DiskIndex?, busy: Bool) throws {
        guard !busy else { throw IndexLibraryError.activeIndex }
        let dir = try validatedDirectory(directory)
        guard isDatabaseName(item.id + ".sqlite") else { throw IndexLibraryError.unsafeIndex }
        let expected = dir.appendingPathComponent(item.id + ".sqlite")
        guard item.url.standardizedFileURL == expected.standardizedFileURL else {
            throw IndexLibraryError.unsafeIndex
        }
        if let active, sameFileURL(active.url, expected) { throw IndexLibraryError.activeIndex }
        guard regularFile(expected) else { throw IndexLibraryError.missingIndex }
        guard isIndexDatabase(expected) else { throw IndexLibraryError.unsafeIndex }

        // Use a pinned directory descriptor and unlinkat so a replaced path cannot
        // redirect deletion outside the cache directory.
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw IndexLibraryError.unsafeDirectory }
        defer { close(fd) }
        let allowed = [expected.lastPathComponent] + suffixes.dropFirst().map { item.id + ".sqlite" + $0 }
        for name in allowed {
            var st = stat()
            let result = name.withCString { fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) }
            if result != 0 {
                if errno == ENOENT { continue }
                throw IndexLibraryError.unsafeIndex
            }
            guard st.st_mode & S_IFMT == S_IFREG else { throw IndexLibraryError.unsafeIndex }
            let rc = name.withCString { unlinkat(fd, $0, 0) }
            guard rc == 0 || errno == ENOENT else { throw IndexLibraryError.unsafeIndex }
        }
    }

    private static func readMetadata(_ url: URL) -> (path: String?, updated: Date?) {
        do {
            let db = try Database(url, write: false)
            var path: String?
            let schema = try Statement(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name='map_info'")
            if try schema.next() {
                let info = try Statement(db, "SELECT path FROM map_info LIMIT 1")
                if try info.next() { path = info.text(0).nilIfEmpty }
            }
            var updated: Date?
            let state = try Statement(db, "SELECT updated FROM state LIMIT 1")
            if try state.next() {
                let stamp = state.int(0)
                if stamp > 0 { updated = Date(timeIntervalSince1970: Double(stamp)) }
            }
            return (path, updated)
        } catch {
            return (nil, nil)
        }
    }

    private static func validatedDirectory(_ url: URL) throws -> URL {
        let candidate = url.standardizedFileURL
        var st = stat()
        guard lstat(candidate.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              candidate.resolvingSymlinksInPath().path == candidate.path else {
            throw IndexLibraryError.unsafeDirectory
        }
        return candidate
    }

    private static func isDatabaseName(_ name: String) -> Bool {
        guard name.hasSuffix(".sqlite") else { return false }
        let stem = name.dropLast(".sqlite".count)
        return stem.utf8.count == 64 && stem.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func regularFile(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
    }

    private static func isIndexDatabase(_ url: URL) -> Bool {
        do {
            let db = try Database(url, write: false)
            let schema = try Statement(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('state','node')")
            let has = try schema.next() && schema.int(0) == 2
            let state = has ? try Statement(db, "SELECT 1 FROM state LIMIT 1").next() : false
            return has && state
        } catch { return false }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG ? Int64(st.st_size) : 0
    }

    private static func sameFileURL(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.resolvingSymlinksInPath() == rhs.standardizedFileURL.resolvingSymlinksInPath()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
