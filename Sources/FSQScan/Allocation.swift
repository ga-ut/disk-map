import Darwin

/// Optional APFS metadata, requested only for cleanup previews. Do not add this
/// payload to Entry: ordinary index scans can have millions of those in memory.
package struct Allocation: Equatable {
    package let device: dev_t
    package let inode: ino_t
    package let links: UInt32
    package let allocated: Int64
    package let privateBytes: Int64?
    package let clone: UInt64?
    package let flags: UInt64?
    package let references: UInt32?

    static let mask = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID |
                                  ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT)

    // Both getattrlist variants pack only the returned fields, aligned to four
    // bytes. Older systems can omit clone reference counts or the whole group.
    init?(device: dev_t, inode: ino_t, links: UInt32, allocated: Int64,
          fields: attrgroup_t, from start: UnsafeRawPointer, end: UnsafeRawPointer) {
        var p = start
        func read<T>(_ flag: Int32, _: T.Type) -> T? {
            guard fields & attrgroup_t(flag) != 0 else { return nil }
            guard end - p >= MemoryLayout<T>.size else { return nil }
            defer { p += MemoryLayout<T>.size }
            return p.loadUnaligned(as: T.self)
        }
        guard fields & ~Self.mask == 0, inode != 0, links > 0, allocated >= 0 else { return nil }
        self.device = device
        self.inode = inode
        self.links = links
        self.allocated = allocated
        privateBytes = read(ATTR_CMNEXT_PRIVATESIZE, Int64.self)
        clone = read(ATTR_CMNEXT_CLONEID, UInt64.self)
        flags = read(ATTR_CMNEXT_EXT_FLAGS, UInt64.self)
        references = read(ATTR_CMNEXT_CLONE_REFCNT, UInt32.self)
        guard (fields & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) == 0 || privateBytes != nil),
              (fields & attrgroup_t(ATTR_CMNEXT_CLONEID) == 0 || clone != nil),
              (fields & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) == 0 || flags != nil),
              (fields & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) == 0 || references != nil) else { return nil }
    }

    package static func file(_ path: String, info: stat) -> Self? {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = 0x8000_0000 // ATTR_CMN_RETURNED_ATTRS
        attrs.forkattr = mask
        let buffer = UnsafeMutableRawPointer.allocate(byteCount:128,alignment:8)
        defer { buffer.deallocate() }
        guard getattrlist(path,&attrs,buffer,128,UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return nil }
        let size = Int(buffer.load(as:UInt32.self))
        let header = 4 + MemoryLayout<attribute_set_t>.size
        guard size >= header, size <= 128, info.st_blocks >= 0, info.st_blocks <= Int64.max / 512 else { return nil }
        let returned = buffer.loadUnaligned(fromByteOffset:4,as:attribute_set_t.self)
        return Self(device:info.st_dev,inode:info.st_ino,links:UInt32(info.st_nlink),
                    allocated:info.st_blocks * 512,fields:returned.forkattr,
                    from:UnsafeRawPointer(buffer) + header,end:UnsafeRawPointer(buffer) + size)
    }
}
