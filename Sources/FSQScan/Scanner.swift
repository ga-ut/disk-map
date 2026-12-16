import Darwin
import Foundation

/// One directory entry. `dir` indexes `ScanResult.dirs` (the containing directory);
/// `child` is this entry's own index in `dirs` when it is a directory, else -1.
package struct Entry {
    package var dir: Int32
    package var child: Int32
    package var name: String
    package var kind: UInt8  // f d l
    package var size: Int64
    package var alloc: Int64
    package var mtime: Int64
    package var hasHardLinks = false
    package var device: Int32 = 0
    package var inode: UInt64 = 0
}

package let kindFile = UInt8(ascii: "f"), kindDir = UInt8(ascii: "d"), kindLink = UInt8(ascii: "l")

/// A scanner failure tied to a path. `code` is a POSIX errno value.
package struct ScanIssue: Equatable, Sendable {
    package let path: String
    package let code: Int32

    package init(path: String, code: Int32) {
        self.path = path
        self.code = code
    }
}

package final class ScanResult {
    package var dirs: [String] = []      // absolute paths; a child dir always gets a larger id than its parent
    package var dirParent: [Int32] = []  // -1 for scan roots
    package var dirMtime: [Int64] = []
    package var dAlloc: [Int64] = []     // direct (non-recursive) sums of non-directory children
    package var dSize: [Int64] = []
    package var dFiles: [Int64] = []
    package var entries: [Entry] = []    // only when scanned with keepEntries
    package var errors: Int { issues.count }
    package var errorPaths: [String] { issues.map(\.path) }
    package var issues: [ScanIssue] = []
    package var exceededLimit = false
    package var unreadableDirectories = Set<String>()

    package func path(_ e: Entry) -> String { joinPath(dirs[Int(e.dir)], e.name) }

    /// Attribute a multiply-linked inode's blocks to the first path in lexical order.
    /// Only candidate entries need a separate lstat for their device and inode.
    package func countLinkedBlocksOnce() {
        struct Identity: Hashable {
            let device: dev_t
            let inode: ino_t
        }
        let links = entries.indices.filter { entries[$0].hasHardLinks }
            .map { (index: $0, path: path(entries[$0])) }
            .sorted { $0.path < $1.path }
        var seen = Set<Identity>()
        for link in links {
            var info = stat()
            guard lstat(link.path, &info) == 0 else {
                let code = errno
                issues.append(ScanIssue(path: link.path, code: code)); continue
            }
            if !seen.insert(Identity(device: info.st_dev, inode: info.st_ino)).inserted {
                dAlloc[Int(entries[link.index].dir)] -= entries[link.index].alloc
                entries[link.index].alloc = 0
            }
        }
    }

    /// Recursive totals per dir id: (alloc, size, files). Parents have smaller ids → one reverse pass.
    package func totals() -> (alloc: [Int64], size: [Int64], files: [Int64]) {
        var al = dAlloc, sz = dSize, nf = dFiles
        for d in stride(from: dirs.count - 1, through: 0, by: -1) {
            let p = Int(dirParent[d])
            if p >= 0 { al[p] += al[d]; sz[p] += sz[d]; nf[p] += nf[d] }
        }
        return (al, sz, nf)
    }
}

/// Snapshot of scan work used to build a cautious, live estimate. `estimatedEntries`
/// is nil until enough directory samples exist to make the frontier useful.
package struct ScanProgress {
    package let entries: Int
    package let processedDirectories: Int
    package let pendingDirectories: Int
    package let estimatedEntries: Int?
    package let elapsed: TimeInterval
}

/// Parallel scan using getattrlistbulk(2): one syscall returns name/type/mtime/size/alloc for a whole
/// batch of directory entries, instead of readdir + lstat per file. Never follows symlinks.
/// Unreadable directories are counted in `errors` and skipped.
///
/// - keepEntries: retain every entry in `entries` (for tree/du/find on one project).
/// - onFiles: called from worker threads (must be thread-safe) with each directory's non-directory entries as soon as it is read, so a
///   whole-disk index never holds millions of entries in memory — that would evict the kernel's metadata
///   cache on a busy machine and make the scan itself slower.
package func scan(_ roots: [String], threads: Int = 8, keepEntries: Bool = true, excluding directory: String? = nil,
          skippingDirectories: Set<String> = [], blockedDirectories: [String:Int32] = [:], entryLimit: Int? = nil, onProgress: ((Int) -> Void)? = nil,
          onScanProgress: ((ScanProgress) -> Void)? = nil,
          readLinkCounts: Bool = false, readIdentities: Bool = false,
          allocationDevice: dev_t? = nil, onAllocation: ((Allocation) -> Void)? = nil, isCancelled: (() -> Bool)? = nil,
          onFiles: ((_ dirPath: String, _ files: ArraySlice<Entry>) -> Void)? = nil) -> ScanResult {
    var excluded = Dictionary(grouping: skippingDirectories, by: parentDir).mapValues { Set($0.map(baseName)) }
    if let directory { excluded[parentDir(directory), default: []].insert(baseName(directory)) }
    let exclusions = excluded
    var scannedEntries = 0
    var processedDirectories = 0
    var discoveredEntries = 0
    var limitedCount = 0
    let scanStarted = DispatchTime.now().uptimeNanoseconds
    var nextTypedUpdate: UInt64 = 0
    var nextUpdate: UInt64 = 0
    let res = ScanResult()
    let cond = NSCondition()
    var stack: [(id: Int32, path: String)] = []
    var pending = 0
    var done = false

    for r in roots {
        var st = stat()
        let status = lstat(r, &st)
        guard status == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            let code = status == 0 ? ENOTDIR : errno
            res.issues.append(ScanIssue(path: r, code: code)); continue
        }
        res.dirs.append(r); res.dirParent.append(-1); res.dirMtime.append(Int64(st.st_mtimespec.tv_sec))
        stack.append((Int32(res.dirs.count - 1), r))
    }
    res.dAlloc = [Int64](repeating: 0, count: res.dirs.count)
    res.dSize = res.dAlloc; res.dFiles = res.dAlloc
    pending = stack.count
    if pending == 0 { return res }

    // Called with cond held. The same throttle covers directory boundaries
    // and intermediate batches inside a single large directory.
    func reportFrontier(_ report: (ScanProgress) -> Void) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= nextTypedUpdate, pending > 0 else { return }
        nextTypedUpdate = now + 400_000_000
        let estimated = processedDirectories >= 32
            ? discoveredEntries + Int(Double(pending) * Double(discoveredEntries) / Double(processedDirectories))
            : nil
        report(ScanProgress(entries: discoveredEntries, processedDirectories: processedDirectories,
                            pendingDirectories: pending, estimatedEntries: estimated,
                            elapsed: Double(now - scanStarted) / 1_000_000_000))
    }

    let finished = DispatchSemaphore(value: 0)
    let nthreads = max(1, threads)
    let worker = {
        var kept: [Entry] = []
        var batch: [Entry] = []      // this directory's entries
        var foundIssues: [ScanIssue] = []
        var failedDirectories = Set<String>()
        let bufSize = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        var childPaths: [String] = []

        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr = attrgroup_t(bitPattern: Int32(bitPattern: 0x8000_0000)) // ATTR_CMN_RETURNED_ATTRS
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
        al.fileattr = attrgroup_t(ATTR_FILE_TOTALSIZE) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        if onAllocation != nil { al.forkattr = Allocation.mask }
        let options = onAllocation == nil ? UInt64(0) : UInt64(FSOPT_ATTR_CMN_EXTENDED)
        if readIdentities || onAllocation != nil { al.commonattr |= attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_FILEID) }
        if readLinkCounts || onAllocation != nil { al.fileattr |= attrgroup_t(ATTR_FILE_LINKCOUNT) }

        while true {
            cond.lock()
            if isCancelled?() == true {
                stack.removeAll()
                done = true
                cond.broadcast()
            }
            while stack.isEmpty && !done { cond.wait() }
            if done || stack.isEmpty { cond.unlock(); break }
            let (id, dpath) = stack.removeLast()
            cond.unlock()

            var reportedEntries = 0
            batch.removeAll(keepingCapacity: true)
            let skipNames = exclusions[dpath]
            let blocked = blockedDirectories.isEmpty ? nil : blockedDirectories[dpath]
            let fd = blocked == nil ? open(dpath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) : -1
            if fd < 0 {
                let code = blocked ?? errno
                foundIssues.append(ScanIssue(path: dpath, code: code)); failedDirectories.insert(dpath)
            } else {
                while isCancelled?() != true {
                    let n = getattrlistbulk(fd, &al, buf, bufSize, options)
                    if n <= 0 {
                        if n < 0 { let code = errno; foundIssues.append(ScanIssue(path: dpath, code: code)); failedDirectories.insert(dpath) }
                        break
                    }
                    var p = UnsafeRawPointer(buf)
                    for _ in 0 ..< Int(n) {
                        let remaining = bufSize - (p - UnsafeRawPointer(buf))
                        let len = remaining >= 4 ? Int(p.loadUnaligned(as: UInt32.self)) : 0
                        guard len >= 4, len <= remaining else {
                            foundIssues.append(ScanIssue(path: dpath, code: EIO)); failedDirectories.insert(dpath)
                            break
                        }
                        guard len >= 4 + MemoryLayout<attribute_set_t>.size else {
                            foundIssues.append(ScanIssue(path: dpath, code: EIO)); p += len; continue
                        }
                        var f = p + 4
                        let ret = f.loadUnaligned(as: attribute_set_t.self)
                        f += MemoryLayout<attribute_set_t>.size
                        var err: UInt32 = 0
                        let recordEnd = p + len
                        if ret.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                            guard recordEnd - f >= 4 else {
                                foundIssues.append(ScanIssue(path:dpath, code:EIO)); p += len; continue
                            }
                            err = f.loadUnaligned(as: UInt32.self); f += 4
                        }
                        guard ret.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0,
                              recordEnd - f >= MemoryLayout<attrreference_t>.size else {
                            let code = err == 0 ? EIO : Int32(truncatingIfNeeded:err)
                            foundIssues.append(ScanIssue(path:dpath, code:code)); p += len; continue
                        }
                        let nref = f.loadUnaligned(as: attrreference_t.self)
                        let namePointer = f + Int(nref.attr_dataoffset)
                        let length = Int(nref.attr_length)
                        guard namePointer >= f + MemoryLayout<attrreference_t>.size, length > 1,
                              recordEnd - namePointer >= length,
                              namePointer.load(fromByteOffset:length - 1, as:UInt8.self) == 0,
                              let name = String(bytes: UnsafeRawBufferPointer(start:namePointer, count:length - 1), encoding:.utf8),
                              !name.utf8.contains(47), !name.utf8.contains(0), name != ".", name != ".." else {
                            foundIssues.append(ScanIssue(path: dpath, code: EILSEQ)); p += len; continue
                        }
                        if err != 0 {
                            let path = joinPath(dpath, name)
                            foundIssues.append(ScanIssue(path: path, code: Int32(truncatingIfNeeded: err))); p += len; continue
                        }
                        f += MemoryLayout<attrreference_t>.size
                        let common = ret.commonattr, file = ret.fileattr
                        var required = (common & attrgroup_t(ATTR_CMN_DEVID) == 0 ? 0 : 4)
                        if common & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 { required += 4 }
                        if common & attrgroup_t(ATTR_CMN_MODTIME) != 0 { required += MemoryLayout<timespec>.size }
                        if common & attrgroup_t(ATTR_CMN_FILEID) != 0 { required += 8 }
                        if file & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 { required += 4 }
                        if file & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 { required += 8 }
                        if file & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 { required += 8 }
                        guard namePointer - f >= required else {
                            foundIssues.append(ScanIssue(path:joinPath(dpath,name), code:EIO)); p += len; continue
                        }
                        var device: Int32 = 0
                        if ret.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                            device = f.loadUnaligned(as: Int32.self); f += 4
                        }
                        var type: UInt32 = 0
                        if ret.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 { type = f.loadUnaligned(as: UInt32.self); f += 4 }
                        var mtime: Int64 = 0
                        if ret.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                            mtime = Int64(f.loadUnaligned(as: timespec.self).tv_sec); f += MemoryLayout<timespec>.size
                        }
                        var inode: UInt64 = 0
                        if ret.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                            inode = f.loadUnaligned(as: UInt64.self); f += 8
                        }
                        var links: UInt32 = 1
                        if ret.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 { links = f.loadUnaligned(as: UInt32.self); f += 4 }
                        var size: Int64 = 0, alloc: Int64 = 0
                        if ret.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 { size = f.loadUnaligned(as: Int64.self); f += 8 }
                        if ret.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 { alloc = f.loadUnaligned(as: Int64.self); f += 8 }
                        p += len
                        if skipNames?.contains(name) == true { continue }
                        let kind = type == 2 ? kindDir : type == 5 ? kindLink : kindFile  // VDIR=2, VLNK=5
                        if let onAllocation {
                            guard common & attrgroup_t(ATTR_CMN_OBJTYPE | ATTR_CMN_DEVID) == attrgroup_t(ATTR_CMN_OBJTYPE | ATTR_CMN_DEVID),
                                  allocationDevice == nil || allocationDevice == device else {
                                foundIssues.append(ScanIssue(path:joinPath(dpath,name), code:EXDEV)); continue
                            }
                            if type == 1 { // VREG. A symlink never contributes its target.
                                let required = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
                                guard file & required == required,
                                      let record = Allocation(device:device, inode:inode, links:links, allocated:alloc,
                                                              fields:ret.forkattr, from:f, end:namePointer) else {
                                    foundIssues.append(ScanIssue(path:joinPath(dpath,name), code:EIO)); continue
                                }
                                onAllocation(record)
                            }
                        }
                        batch.append(Entry(dir: id, child: -1, name: name, kind: kind, size: size, alloc: alloc, mtime: mtime, hasHardLinks: links > 1, device: device, inode: inode))
                    }
                    if let entryLimit, batch.count > entryLimit {
                        cond.lock()
                        res.exceededLimit = true
                        cond.unlock()
                        break
                    }
                    if let onScanProgress, batch.count - reportedEntries >= 4096 {
                        cond.lock()
                        discoveredEntries += batch.count - reportedEntries
                        reportedEntries = batch.count
                        reportFrontier(onScanProgress)
                        cond.unlock()
                    }
                }
                close(fd)
            }

            // Directories first (they need ids under the lock), then the plain entries.
            batch.sort { ($0.kind == kindDir ? 0 : 1) < ($1.kind == kindDir ? 0 : 1) }
            let ndirs = batch.firstIndex { $0.kind != kindDir } ?? batch.count
            var sa: Int64 = 0, ss: Int64 = 0
            for e in batch[ndirs...] { sa += e.alloc; ss += e.size }
            childPaths.removeAll(keepingCapacity: true)
            for e in batch[..<ndirs] { childPaths.append(joinPath(dpath, e.name)) }  // strings built outside the lock

            cond.lock()
            if let entryLimit {
                limitedCount += batch.count
                if limitedCount > entryLimit || res.exceededLimit {
                    res.exceededLimit = true
                    stack.removeAll()
                    done = true
                    cond.broadcast()
                    cond.unlock()
                    break
                }
            }
            if let onProgress {
                scannedEntries += batch.count
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= nextUpdate {
                    nextUpdate = now + 400_000_000
                    onProgress(scannedEntries)
                }
            }
            if onScanProgress != nil {
                // Maintain counters under cond alongside the frontier. Waiting
                // directories use the observed mean fanout as a conservative
                // first-scan denominator; suppress it until 32 samples exist.
                discoveredEntries += batch.count - reportedEntries
                processedDirectories += 1
            }
            res.dAlloc[Int(id)] = sa; res.dSize[Int(id)] = ss; res.dFiles[Int(id)] = Int64(batch.count - ndirs)
            for k in 0 ..< ndirs {
                let cid = Int32(res.dirs.count)
                res.dirs.append(childPaths[k]); res.dirParent.append(id); res.dirMtime.append(batch[k].mtime)
                res.dAlloc.append(0); res.dSize.append(0); res.dFiles.append(0)
                stack.append((cid, childPaths[k]))
                batch[k].child = cid
            }
            pending += ndirs - 1
            if let onScanProgress { reportFrontier(onScanProgress) }
            if pending == 0 {
                done = true; cond.broadcast()
            } else {
                for _ in 0 ..< min(ndirs, nthreads) { cond.signal() }  // no-op when nobody waits
            }
            cond.unlock()

            if let onFiles, ndirs < batch.count { onFiles(dpath, batch[ndirs...]) }  // callback is thread-safe
            if keepEntries {
                kept.append(contentsOf: batch)
                if kept.count >= 32768 {
                    cond.lock()
                    res.entries.append(contentsOf: kept)
                    cond.unlock()
                    kept.removeAll(keepingCapacity: true)
                }
            }
        }

        cond.lock()
        res.entries.append(contentsOf: kept)
        res.issues.append(contentsOf: foundIssues)
        res.unreadableDirectories.formUnion(failedDirectories)
        cond.unlock()
        finished.signal()
    }

    // Dedicated threads (not GCD): workers block on the condition, and GCD would not replace them.
    // A single preview worker stays on the calling background task so that
    // cancellation is visible even in the middle of a large candidate.
    if nthreads == 1 && onAllocation != nil {
        worker()
    } else {
        for _ in 0 ..< nthreads {
            let t = Thread(block: worker)
            t.stackSize = 1 << 20
            t.start()
        }
        for _ in 0 ..< nthreads { finished.wait() }
    }
    if let onScanProgress {
        cond.lock()
        let entries = discoveredEntries, directories = processedDirectories
        cond.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        onScanProgress(ScanProgress(entries: entries, processedDirectories: directories,
                                    pendingDirectories: 0, estimatedEntries: entries,
                                    elapsed: Double(now - scanStarted) / 1_000_000_000))
    }
    return res
}

package func parentDir(_ p: String) -> String {
    guard let i = p.lastIndex(of: "/") else { return "." }
    return i == p.startIndex ? "/" : String(p[..<i])
}

package func baseName(_ p: String) -> String {
    guard let i = p.lastIndex(of: "/") else { return p }
    return String(p[p.index(after: i)...])
}

package func joinPath(_ dir: String, _ name: String) -> String { dir == "/" ? "/" + name : dir + "/" + name }
