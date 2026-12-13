import CoreGraphics
import Darwin
import Foundation
import FSQScan

// The startup tree already exposes Data through firmlinks such as /Users.
enum StartupScan {
    static func exclusions(mounts: [String]) -> Set<String> {
        let data = "/System/Volumes/Data"
        var paths: Set<String> = ["/dev", "/System/Volumes"]
        for mount in mounts where mount != "/" && mount != data {
            paths.insert(mount)
            if mount.hasPrefix(data + "/") {
                paths.insert(String(mount.dropFirst(data.count)))
            }
        }
        return paths
    }

    static func exclusions() -> Set<String> {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        defer { free(table) }
        let mounts = UnsafeBufferPointer(start: table, count: Int(max(0, count))).map { entry in
            withUnsafeBytes(of: entry.f_mntonname) { String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
        }
        return exclusions(mounts: mounts)
    }
}

struct MapEntry {
    let name: String
    let path: String
    let kind: UInt8
    let bytes: Int64
    let device: Int64
    let inode: Int64
    var child = -1
}

final class DiskSnapshot {
    let path: String
    let total, files, folders: Int64
    let lastIndexUpdate: Date
    var updated: Date { details.scanned ?? lastIndexUpdate }
    let errors: Int
    let readHealth: ReadHealth
    let details: MapDetails
    private(set) var entries: [MapEntry] = []
    private(set) var children: [[Int]] = []

    init(db: Database, path: String, id: Int64) throws {
        self.path = path
        let header = try Statement(db, "SELECT bytes,files,folders,updated,errors FROM node,state WHERE id=?")
        header.bind(1, id)
        guard try header.next() else { throw IndexError("저장한 지도를 열 수 없습니다.") }
        total = header.int(0); files = header.int(1); folders = header.int(2)
        lastIndexUpdate = Date(timeIntervalSince1970: Double(header.int(3)))
        errors = Int(header.int(4))
        details = try MapDetails(db, path: path, legacyErrors: errors)
        readHealth = try ReadHealth.load(db, scope:path, total:errors, legacy:details.unknownErrors,
                                         checked:details.scanned != nil)
        let columns = "SELECT id,name,kind,bytes,dev,ino FROM node WHERE parent=?"
        let all = try Statement(db, columns + " ORDER BY bytes DESC,name")
        let visible = try Statement(db, columns + " AND bytes>0 ORDER BY bytes DESC,name")
        func load(_ parent: Int64, _ prefix: String, level: Int) throws -> Int {
            let group = children.count
            children.append([])
            let query = level == 0 ? all : visible
            query.reset(); query.bind(1, parent)
            var nested: [(Int, Int64)] = []
            while try query.next() {
                let row = entries.count, kind = UInt8(query.int(2)), bytes = query.int(3), name = query.text(1)
                entries.append(MapEntry(name: name, path: joinPath(prefix, name), kind: kind, bytes: bytes,
                                        device: query.int(4), inode: query.int(5)))
                children[group].append(row)
                if kind == kindDir && level < 2 && bytes > 0 && bytes >= total / 1000 {
                    nested.append((row, query.int(0)))
                }
            }
            for (row, id) in nested {
                let child = try load(id, entries[row].path, level: level + 1)
                entries[row].child = child
            }
            return group
        }
        _ = try load(id, path, level: 0)
    }

    func size(_ id: Int) -> Int64 { entries[id].bytes }
}

extension DiskIndex {
    func page(_ requested: String, cancelled: @escaping () -> Bool = { false }) throws -> DiskSnapshot {
        guard !cancelled() else { throw CancellationError() }
        guard FileManager.default.fileExists(atPath: url.path) else { throw IndexUnavailable() }
        let db = try Database(url, write: false)
        let cancellation = DatabaseCancellation(db, cancelled)
        defer { cancellation.stop() }
        return try db.transaction(write: false) {
            var path = Self.contained(requested, in: root) ? requested : root
            let kind = try Statement(db, "SELECT kind FROM node WHERE id=?")
            while true {
                if let id = try node(path, in: db) {
                    kind.reset(); kind.bind(1, id)
                    if try kind.next(), kind.int(0) == Int64(kindDir) {
                        return try DiskSnapshot(db: db, path: path, id: id)
                    }
                }
                if path == root { throw IndexUnavailable() }
                path = parentDir(path)
            }
        }
    }
}

struct MapTile {
    let id: Int
    let box: CGRect
    let family: Int
    let level: Int
}

enum DiskLayout {
    static func tiles(_ data: DiskSnapshot, dir: Int, in bounds: CGRect) -> [MapTile] {
        var tiles = [MapTile]()
        func place(_ directory: Int, _ frame: CGRect, _ level: Int, _ family: Int?) {
            let ids = data.children[directory]
            var sums = [0.0]
            for id in ids {
                let size = data.size(id)
                if size <= 0 { break }
                sums.append(sums.last! + Double(size))
            }
            guard sums.count > 1, frame.width > 0, frame.height > 0 else { return }
            func split(_ first: Int, _ end: Int, _ box: CGRect) {
                if end == first + 1 {
                    let id = ids[first], child = data.entries[id].child
                    let color = family ?? first
                    tiles.append(MapTile(id: id, box: box, family: color, level: level))
                    if child >= 0, level < 2, box.width >= 80, box.height >= 65 {
                        let inside = CGRect(x: box.minX + 3, y: box.minY + 24,
                                            width: box.width - 6, height: box.height - 27)
                        place(Int(child), inside, level + 1, color)
                    }
                    return
                }
                if max(box.width, box.height) < 2 || min(box.width, box.height) < 0.6 { return }
                let total = sums[end] - sums[first]
                let half = (sums[first] + sums[end]) / 2
                var low = first + 1, high = end - 1
                while low < high {
                    let mid = (low + high) / 2
                    if sums[mid] < half { low = mid + 1 } else { high = mid }
                }
                let cut = low > first + 1 && half - sums[low-1] < abs(sums[low] - half) ? low - 1 : low
                let wide = box.width >= box.height
                let extent = wide ? box.width : box.height
                let (a, b) = box.divided(atDistance: extent * (sums[cut] - sums[first]) / total,
                                         from: wide ? .minXEdge : .minYEdge)
                split(first, cut, a)
                split(cut, end, b)
            }
            split(0, sums.count - 1, frame)
        }
        place(dir, bounds, 0, nil)
        return tiles
    }
}
