import Darwin
import Foundation
import FSQScan

struct ReclaimEstimate: Equatable {
    let bytes: Int64
    let uncertain: Bool
}

/// Snapshot of reclaimable blocks, independent of the authority to remove a
/// file. Retain totals per set of required roots, never a second file index.
struct ReclaimInventory {
    private var indices = [String:Int]()
    private var unavailable = Set<Int>()
    private var uncertain = Set<Int>()
    private var wholeClones = Set<Set<Int>>()
    private var amounts = [Set<Int>:Int64]()

    func estimate(for paths: Set<String>) -> ReclaimEstimate? {
        let selected = Set(paths.compactMap { indices[$0] })
        guard selected.count == paths.count, selected.isDisjoint(with:unavailable) else { return nil }
        var bytes: Int64 = 0
        for (required,amount) in amounts where required.isSubset(of:selected) {
            guard amount <= Int64.max - bytes else { return nil }
            bytes += amount
        }
        let partial = !selected.isDisjoint(with:uncertain) || wholeClones.contains { $0.isSubset(of:selected) }
        return ReclaimEstimate(bytes:bytes, uncertain:partial)
    }

    private struct Identity: Hashable {
        let device: dev_t
        let number: UInt64
    }
    private struct Group {
        let record: Allocation
        var roots: Set<Int>
        var count: Int
    }

    private struct Collector {
        var result = ReclaimInventory()
        var links = [Identity:Group]()
        var clones = [Identity:Group]()

        mutating func observe(_ record: Allocation, root: Set<Int>) {
            guard record.allocated > 0 else { return }
            if record.links == 1 {
                account(record,roots:root)
                return
            }
            let key = Identity(device:record.device,number:record.inode)
            if var group = links[key] {
                group.roots.formUnion(root)
                group.count += 1
                if group.record != record || group.count > record.links {
                    result.unavailable.formUnion(group.roots)
                }
                links[key] = group
            } else if links.count + clones.count >= 500_000 {
                result.uncertain.formUnion(root)
            } else {
                links[key] = Group(record:record,roots:root,count:1)
            }
        }

        mutating func add(_ amount: Int64, roots: Set<Int>) {
            let old = result.amounts[roots,default:0]
            guard amount >= 0, amount <= Int64.max - old else {
                result.unavailable.formUnion(roots)
                return
            }
            result.amounts[roots] = old + amount
        }

        // Called once per inode, only when every path to it is in the inventory.
        mutating func account(_ record: Allocation, roots: Set<Int>) {
            guard let bytes = record.privateBytes, bytes >= 0, bytes <= record.allocated else {
                result.unavailable.formUnion(roots)
                return
            }
            if bytes == record.allocated {
                add(bytes,roots:roots)
                return
            }
            guard let id = record.clone, id != 0, let refs = record.references, refs > 1,
                  let flags = record.flags, flags & UInt64(EF_SHARES_ALL_BLOCKS) != 0, bytes == 0 else {
                // Copy-on-write has split the stream, or the SDK/volume cannot
                // describe it fully. Only the known private portion is usable.
                add(bytes,roots:roots)
                result.uncertain.formUnion(roots)
                return
            }
            let key = Identity(device:record.device,number:id)
            if var group = clones[key] {
                group.roots.formUnion(roots)
                group.count += 1
                if group.record.references != refs || group.record.allocated != record.allocated || group.count > refs {
                    result.unavailable.formUnion(group.roots)
                }
                clones[key] = group
            } else if links.count + clones.count >= 500_000 {
                result.uncertain.formUnion(roots)
            } else {
                clones[key] = Group(record:record,roots:roots,count:1)
            }
        }

        mutating func finish() throws -> ReclaimInventory {
            for group in links.values {
                try Task.checkCancellation()
                if group.count == group.record.links { account(group.record,roots:group.roots) }
            }
            // A full clone group can contribute only once, and only if the
            // selection covers every inode and all hard links to those inodes.
            for group in clones.values {
                try Task.checkCancellation()
                guard group.record.references == UInt32(group.count) else { continue }
                // A different stream (such as a partially edited third copy)
                // can still retain some extents even when this stream is gone.
                result.wholeClones.insert(group.roots)
                add(group.record.allocated,roots:group.roots)
            }
            return result
        }
    }

    static func measure(paths: [String]) throws -> Self {
        var collector = Collector()
        let ordered = paths.sorted { $0 + "/" < $1 + "/" }
        var previous: String?
        for (i,path) in ordered.enumerated() {
            try Task.checkCancellation()
            guard path.hasPrefix("/"), path != "/", !path.hasSuffix("/"),
                  previous.map({ !path.hasPrefix($0 + "/") && path != $0 }) ?? true else {
                throw IndexError("계산할 항목이 겹치거나 경로가 잘못되었습니다.")
            }
            previous = path
            collector.result.indices[path] = i
            let root: Set<Int> = [i]
            var info = stat()
            guard lstat(path,&info) == 0 else { collector.result.unavailable.insert(i); continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let snapshot = scan([path],threads:1,keepEntries:false,entryLimit:1_000_000,
                                    allocationDevice:info.st_dev,
                                    onAllocation:{ collector.observe($0,root:root) },isCancelled:{ Task.isCancelled })
                try Task.checkCancellation()
                if snapshot.errors != 0 || snapshot.exceededLimit { collector.result.unavailable.insert(i) }
            case S_IFREG:
                if let file = Allocation.file(path,info:info) { collector.observe(file,root:root) }
                else { collector.result.unavailable.insert(i) }
            default: collector.result.unavailable.insert(i)
            }
        }
        return try collector.finish()
    }

    /// Keep I/O off the main actor and stop it when its sheet is dismissed.
    static func preview(_ paths: [String]) async -> Self? {
        let worker = Task.detached(priority:.utility) { try? measure(paths:paths) }
        return await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
    }
}
