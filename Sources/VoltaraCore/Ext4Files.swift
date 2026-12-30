import Foundation

// MARK: - inodes, extent trees, block mapping, file data

extension Ext4Writer {
    static let extentMagic: UInt16 = 0xF30A
    static let extentsFlag: UInt32 = 0x8_0000, indexFlag: UInt32 = 0x1_000
    static let maxExtentLength: UInt32 = 0x7FFF
    var entriesPerBlock: Int { (bs - 12) / 12 }   // leaves room for the 4-byte checksum tail
    var pointersPerBlock: UInt64 { UInt64(bs / 4) }
    var bs64: UInt64 { UInt64(bs) }

    func now32() -> UInt32 { UInt32(clamping: Int(now().timeIntervalSince1970)) }

    // MARK: inodes

    /// A fresh inode: links 1, times now, random generation; extent-mapped when the fs has the feature.
    func newInode(_ type: FileType, perm: UInt16, group: UInt32) throws -> UInt32 {
        let n = try allocInode(group: group)
        var raw = Data(count: Int(fs.inodeSize))
        let kind: UInt16 = switch type { case .regular: 0x8000; case .directory: 0x4000; case .symlink: 0xA000; default: 0 }
        raw.set16(0x00, kind | (perm & 0o7777))
        let t = now32()
        raw.set32(0x08, t); raw.set32(0x0C, t); raw.set32(0x10, t)
        raw.set16(0x1A, 1)
        raw.set32(0x64, UInt32.random(in: 1...UInt32.max))
        if fs.inodeSize > 128 { raw.set16(0x80, wantExtraIsize); raw.set32(0x90, t) }
        if type != .symlink { initExtentRoot(&raw) }
        try putInode(n, &raw)
        return n
    }

    func initExtentRoot(_ raw: inout Data) {
        guard hasExtents else { return }
        raw.set32(0x20, raw.u32(0x20) | Self.extentsFlag)
        raw.set16(0x28, Self.extentMagic); raw.set16(0x2C, 4)   // entries 0, max 4, depth 0
    }

    func setSize(_ raw: inout Data, _ type: FileType, _ size: UInt64) {
        raw.set32(0x04, UInt32(truncatingIfNeeded: size))
        if fs.hasHugeFile && type == .regular { raw.set32(0x6C, UInt32(truncatingIfNeeded: size >> 32)) }
    }

    func setBlocks(_ raw: inout Data, _ blocks: UInt64) {
        raw.set32(0x1C, UInt32(truncatingIfNeeded: blocks))
        if fs.hasHugeFile { raw.set16(0x74, UInt16(truncatingIfNeeded: blocks >> 32)) }
    }

    /// ctime and mtime.
    func touch(_ raw: inout Data) { raw.set32(0x0C, now32()); raw.set32(0x10, now32()) }

    /// The inode's bytes, through the transaction cache (holes and unwritten blocks read as zeros).
    func readBlocks(_ ino: Inode, raw: Data) throws -> Data {
        var out = Data()
        let ext = ino.usesExtents ? try flatExtents(ino) : []
        for lb in 0..<UInt32(clamping: (ino.size + bs64 - 1) / bs64) {
            if ino.usesExtents {
                if let e = extentCovering(ext, lb)?.extent, e.initialized { out += try block(e.physical + UInt64(lb - e.logical)) } else { out += Data(count: bs) }
            } else if let p = try indirectBlock(raw, ino.id, lb) { out += try block(p) } else { out += Data(count: bs) }
        }
        return out
    }

    // MARK: extent trees

    /// Metadata blocks below the root of the inode's extent tree.
    func extentTreeBlocks(_ ino: Inode) throws -> [UInt64] {
        guard ino.usesExtents, ino.iBlock.u16(6) > 0 else { return [] }
        var out: [UInt64] = []
        func walk(_ d: Data, _ depth: UInt16) throws {
            for i in 0..<Int(d.u16(2)) {
                let o = 12 + 12 * i, child = UInt64(d.u16(o + 8)) << 32 | UInt64(d.u32(o + 4))
                if depth == 1 { out.append(child) } else { try walk(try block(child), depth - 1) }
            }
        }
        try walk(ino.iBlock, ino.iBlock.u16(6))
        return out
    }

    func flatExtents(_ ino: Inode) throws -> [Extent] {
        try Ext4.parseExtentTree(root: ino.iBlock, readBlock: { try self.block($0) })
    }

    /// Stores `ext` (sorted, non-overlapping) as the inode's extent tree, allocating metadata blocks in `group`; returns their count.
    /// ponytail: the whole tree is rebuilt per operation; incremental insertion if fragmentation ever makes that slow.
    func writeExtentTree(_ n: UInt32, _ raw: inout Data, _ ext: [Extent], group: UInt32) throws -> Int {
        let per = entriesPerBlock, gen = raw.u32(0x64)
        guard ext.count <= 4 * per * per else { throw Ext4Error.unsupported("\(ext.count) extents in one file") }
        // depth 0: extents; depth ≥ 1: index entries, where `physical` is the child block
        func node(_ level: [Extent], depth: UInt16) throws -> UInt64 {
            let b = try allocBlocks(group: group, max: 1).start
            var d = Data(count: bs)
            d.set16(0, Self.extentMagic); d.set16(2, UInt16(level.count)); d.set16(4, UInt16(per)); d.set16(6, depth)
            for (i, e) in level.enumerated() {
                let o = 12 + 12 * i
                d.set32(o, e.logical)
                if depth == 0 { d.set16(o + 4, UInt16(e.length | (e.initialized ? 0 : 0x8000))); d.set16(o + 6, UInt16(truncatingIfNeeded: e.physical >> 32)); d.set32(o + 8, UInt32(truncatingIfNeeded: e.physical)) }
                else { d.set32(o + 4, UInt32(truncatingIfNeeded: e.physical)); d.set16(o + 8, UInt16(truncatingIfNeeded: e.physical >> 32)) }
            }
            if fs.hasMetadataCsum {
                let off = 12 + per * 12
                d.set32(off, Crc32c.update(Crc32c.update(Crc32c.update(fs.csumSeed, le32: n), le32: gen), Data(d[0..<off])))
            }
            put(b, d)
            return b
        }
        var level = ext, depth: UInt16 = 0, meta = 0
        if level.count > 4 {
            repeat {
                var next: [Extent] = []
                for o in stride(from: 0, to: level.count, by: per) {
                    let chunk = Array(level[o..<min(o + per, level.count)])
                    next.append(Extent(logical: chunk[0].logical, length: 1, physical: try node(chunk, depth: depth), initialized: true))
                }
                level = next; meta += next.count; depth += 1
            } while level.count > 4
        }
        var root = Data(count: 60)
        root.set16(0, Self.extentMagic); root.set16(2, UInt16(level.count)); root.set16(4, 4); root.set16(6, depth)
        for (i, e) in level.enumerated() {
            let o = 12 + 12 * i
            root.set32(o, e.logical)
            if depth == 0 { root.set16(o + 4, UInt16(e.length | (e.initialized ? 0 : 0x8000))); root.set16(o + 6, UInt16(truncatingIfNeeded: e.physical >> 32)); root.set32(o + 8, UInt32(truncatingIfNeeded: e.physical)) }
            else { root.set32(o + 4, UInt32(truncatingIfNeeded: e.physical)); root.set16(o + 8, UInt16(truncatingIfNeeded: e.physical >> 32)) }
        }
        raw.replaceSubrange(0x28..<0x64, with: root)
        return meta
    }

    /// Coalesces neighbours that are logically and physically adjacent, both halves equally initialized.
    static func mergeExtents(_ ext: [Extent]) -> [Extent] {
        var out: [Extent] = []
        for e in ext {
            if let last = out.last, last.initialized == e.initialized, last.logical + last.length == e.logical, last.physical + UInt64(last.length) == e.physical, last.length + e.length <= maxExtentLength {
                out[out.count - 1] = Extent(logical: last.logical, length: last.length + e.length, physical: last.physical, initialized: last.initialized)
            } else { out.append(e) }
        }
        return out
    }

    func extentCovering(_ ext: [Extent], _ lb: UInt32) -> (index: Int, extent: Extent)? {
        for (i, e) in ext.enumerated() where lb >= e.logical && lb < e.logical + e.length { return (i, e) }
        return nil
    }

    /// The unwritten extent covering `lb` becomes initialized there, keeping an unwritten remainder on each side.
    func initializeBlock(_ ext: inout [Extent], _ lb: UInt32) {
        guard let (i, e) = extentCovering(ext, lb), !e.initialized else { return }
        var parts: [Extent] = []
        if lb > e.logical { parts.append(Extent(logical: e.logical, length: lb - e.logical, physical: e.physical, initialized: false)) }
        parts.append(Extent(logical: lb, length: 1, physical: e.physical + UInt64(lb - e.logical), initialized: true))
        if lb + 1 < e.logical + e.length { parts.append(Extent(logical: lb + 1, length: e.logical + e.length - lb - 1, physical: e.physical + UInt64(lb + 1 - e.logical), initialized: false)) }
        ext.replaceSubrange(i...i, with: parts)
    }

    // MARK: indirect blocks (ext2/3)

    /// Logical block `lb` of a block-mapped inode → block number; nil for a hole. Reads through the cache.
    func indirectBlock(_ raw: Data, _ n: UInt32, _ lb: UInt32) throws -> UInt64? {
        let ino = Inode(id: n, raw: raw, hugeFile: fs.hasHugeFile)
        return try ino.physicalOffset(logical: lb, of: ino, extents: [], blockSize: fs.blockSize, read: { try self.block($0 / UInt64(self.bs)) }).map { $0 / bs64 }
    }

    /// Maps `lb`, allocating the data block and any missing indirect blocks on the way.
    func indirectSlotAllocating(_ raw: inout Data, _ n: UInt32, _ lb: UInt32, group: UInt32) throws -> (block: UInt64, created: Bool) {
        func zeroBlock() throws -> UInt32 {
            let b = try allocBlocks(group: group, max: 1).start
            put(b, Data(count: bs))
            return UInt32(b)
        }
        if lb < 12 {   // direct pointer in the inode
            var p = raw.u32(0x28 + Int(lb) * 4)
            let created = p == 0
            if created { p = try allocDataBlock(group); raw.set32(0x28 + Int(lb) * 4, p) }
            return (UInt64(p), created)
        }
        var m = UInt64(lb) - 12, depth = 1
        if m >= pointersPerBlock { m -= pointersPerBlock; depth = 2 }
        if m >= pointersPerBlock * pointersPerBlock { m -= pointersPerBlock * pointersPerBlock; depth = 3 }
        // `container` holds, at `ptrSlot`, the pointer to the current level's block: the inode for the top level, a pointer block below.
        var container: UInt64? = nil, ptrSlot = 0x28 + Int(11 + depth) * 4
        for level in stride(from: depth, through: 1, by: -1) {
            var stride: UInt64 = 1
            for _ in 1..<level { stride *= pointersPerBlock }
            let slot = Int(m / stride) * 4   // the child of this level within its block
            var p: UInt32 = try container.map { try block($0).u32(ptrSlot) } ?? raw.u32(ptrSlot)
            if p == 0 {
                p = try zeroBlock()
                if let b = container { var d = try block(b); d.set32(ptrSlot, p); put(b, d) } else { raw.set32(ptrSlot, p) }
            }
            var d = try block(UInt64(p))
            if level == 1 {
                let created = d.u32(slot) == 0
                if created { d.set32(slot, try allocDataBlock(group)); put(UInt64(p), d) }
                return (UInt64(d.u32(slot)), created)
            }
            var child = d.u32(slot)
            if child == 0 { child = try zeroBlock(); d.set32(slot, child); put(UInt64(p), d) }
            container = UInt64(p); ptrSlot = slot
            m %= stride
        }
        throw Ext4Error.corrupt("indirect mapping of logical block \(lb)")
    }

    /// A data block: not journaled, not zeroed on disk — the writer fills it.
    private func allocDataBlock(_ group: UInt32) throws -> UInt32 { UInt32(try allocBlocks(group: group, max: 1).start) }

    /// Data blocks plus indirect blocks of a block-mapped inode.
    func indirectBlockCount(_ raw: Data) throws -> Int {
        var count = 0
        func walk(_ p: UInt32, _ depth: Int) throws {
            guard p != 0 else { return }
            count += 1
            let d = try block(UInt64(p))
            for i in 0..<Int(pointersPerBlock) where d.u32(i * 4) != 0 {
                if depth == 1 { count += 1 } else { try walk(d.u32(i * 4), depth - 1) }
            }
        }
        for i in 0..<12 where raw.u32(0x28 + i * 4) != 0 { count += 1 }
        for level in 1...3 { try walk(raw.u32(0x28 + (11 + level) * 4), level) }
        return count
    }

    /// Frees data blocks at `lb >= keep` and drops indirect blocks left empty.
    func truncateIndirect(_ raw: inout Data, _ keep: UInt32) throws {
        let ppb = pointersPerBlock
        let bases: [UInt64] = [12, 12 + ppb, 12 + ppb + ppb * ppb]
        func freeBeyond(_ p: UInt32, _ base: UInt64, _ depth: Int) throws {
            guard p != 0 else { return }
            var d = try block(UInt64(p)), changed = false
            for i in 0..<Int(ppb) {
                let child = d.u32(i * 4)
                guard child != 0 else { continue }
                if depth == 1 {
                    if base + UInt64(i) >= UInt64(keep) { try freeBlocks(UInt64(child), 1); d.set32(i * 4, 0); changed = true }
                } else {
                    try freeBeyond(child, base + UInt64(i) * (depth == 2 ? ppb : ppb * ppb), depth - 1)
                }
            }
            if changed { put(UInt64(p), d) }
        }
        for level in 1...3 { try freeBeyond(raw.u32(0x28 + (11 + level) * 4), bases[level - 1], level) }
        for i in 0..<12 where raw.u32(0x28 + i * 4) != 0 && UInt64(i) >= UInt64(keep) { try freeBlocks(UInt64(raw.u32(0x28 + i * 4)), 1); raw.set32(0x28 + i * 4, 0) }
        func prune(_ p: UInt32, _ depth: Int) throws -> Bool {   // frees empty children; true when `p` is empty itself
            let d = try block(UInt64(p))
            if depth > 1 {
                var copy = d
                for i in 0..<Int(ppb) {
                    let c = d.u32(i * 4)
                    if c != 0, try prune(c, depth - 1) { try freeBlocks(UInt64(c), 1); copy.set32(i * 4, 0) }
                }
                if copy != d { put(UInt64(p), copy) }
            }
            return try block(UInt64(p)).allSatisfy { $0 == 0 }
        }
        for level in 1...3 {
            let p = raw.u32(0x28 + (11 + level) * 4)
            if p != 0, try prune(p, level) { try freeBlocks(UInt64(p), 1); raw.set32(0x28 + (11 + level) * 4, 0) }
        }
    }

    // MARK: file data

    /// Group to allocate in next: where the last block went, else the inode's own.
    func allocationGroup(_ n: UInt32, _ ino: Inode, _ ext: [Extent], _ raw: Data) -> UInt32 {
        if let last = ext.last { return group(ofBlock: last.physical + UInt64(last.length - 1)) }
        if !ino.usesExtents { for i in (0..<12).reversed() where raw.u32(0x28 + i * 4) != 0 { return group(ofBlock: UInt64(raw.u32(0x28 + i * 4))) } }
        return group(ofInode: n)
    }

    /// Writes `data` at `offset`. Directory content (`metadata: true`) is journaled; file data reaches the device before the journal does.
    /// Sets size, block count and times in the inode. No commit: the caller finishes the transaction.
    func writeDataInternal(_ n: UInt32, offset: UInt64, _ data: Data, metadata: Bool) throws {
        var raw = try rawInode(n)
        var blocks: UInt64 = 0
        let ino = Inode(id: n, raw: raw, hugeFile: fs.hasHugeFile)
        guard ino.type == .regular || ino.type == .directory || ino.type == .symlink else { throw POSIXError(.EPERM) }
        guard !data.isEmpty else { return }
        let end = offset.clampedPlus(UInt64(data.count))
        guard end <= (fs.hasHugeFile && ino.type == .regular ? UInt64.max - bs64 : UInt64(UInt32.max)) else { throw POSIXError(.EFBIG) }
        var ext = ino.usesExtents ? try flatExtents(ino) : []
        let goal = allocationGroup(n, ino, ext, raw)
        var fresh: Set<UInt64> = [], previouslyUnwritten: Set<UInt32> = []
        let first = UInt32(offset / bs64), last = UInt32((end - 1) / bs64)

        // 1. blocks that do not exist yet, in runs
        if ino.usesExtents {
            var lb = first
            while lb <= last {
                if extentCovering(ext, lb) == nil {
                    var run: UInt32 = 1
                    while lb + run <= last, extentCovering(ext, lb + run) == nil { run += 1 }
                    var need = run
                    while need > 0 {
                        let a = try allocBlocks(group: goal, max: need)
                        ext.append(Extent(logical: lb, length: a.count, physical: a.start, initialized: true))
                        for i in 0..<UInt64(a.count) { fresh.insert(a.start + i) }
                        lb += a.count; need -= a.count
                    }
                } else { lb += 1 }
            }
            ext.sort { $0.logical < $1.logical }
            ext = Self.mergeExtents(ext)
            for lb in first...last {   // writing into a preallocated block makes it real; its old contents must not leak
                if let c = extentCovering(ext, lb), !c.extent.initialized { previouslyUnwritten.insert(lb) }
                initializeBlock(&ext, lb)
            }
        }
        // 2. the bytes
        var pos = offset, i = 0
        while pos < end {
            let lb = UInt32(pos / bs64), inBlock = Int(pos % bs64), len = min(bs - inBlock, Int(end - pos))
            let chunk = Data(data[i..<i + len]); i += len
            let phys: UInt64, blank: Bool
            if ino.usesExtents {
                guard let e = extentCovering(ext, lb)?.extent else { throw Ext4Error.corrupt("extent for block \(lb) of inode \(n)") }
                let b = e.physical + UInt64(lb - e.logical)
                phys = b * bs64; blank = fresh.contains(b) || previouslyUnwritten.contains(lb)
            } else {
                let s = try indirectSlotAllocating(&raw, n, lb, group: goal)
                phys = s.block * bs64; blank = s.created
            }
            if metadata {
                var blk = blank ? Data(count: bs) : try block(phys / bs64)
                blk.replaceSubrange(inBlock..<inBlock + len, with: chunk)
                put(phys / bs64, blk)
            } else if len == bs {
                try dev.write(offset: phys, chunk)
            } else {
                var blk = blank ? Data(count: bs) : try dev.read(offset: phys, length: bs)
                blk.replaceSubrange(inBlock..<inBlock + len, with: chunk)
                try dev.write(offset: phys, blk)
            }
            pos += UInt64(len)
        }
        // 3. metadata
        if ino.usesExtents {
            for b in try extentTreeBlocks(ino) { try freeBlocks(b, 1) }   // rebuilt below, possibly on the same blocks
            let meta = try writeExtentTree(n, &raw, ext, group: goal)
            blocks = UInt64(ext.reduce(0) { $0 + $1.length }) + UInt64(meta)
        } else {
            blocks = UInt64(try indirectBlockCount(raw))
        }
        setBlocks(&raw, blocks * bs64 / 512)   // i_blocks counts 512-byte sectors
        setSize(&raw, ino.type, max(ino.size, end))
        touch(&raw)
        try putInode(n, &raw)
    }

    /// Sets the size; blocks beyond it are freed, a partial last block is zeroed past the end. Growing only records the size.
    func truncateInternal(_ n: UInt32, _ size: UInt64) throws {
        var raw = try rawInode(n)
        let ino = Inode(id: n, raw: raw, hugeFile: fs.hasHugeFile)
        guard ino.type == .regular || ino.type == .directory || ino.type == .symlink else { throw POSIXError(.EPERM) }
        let keep = UInt32(clamping: (size + bs64 - 1) / bs64)
        var blocks: UInt64 = 0, tailBlock: UInt64?
        if ino.usesExtents {
            var kept: [Extent] = []
            for e in try flatExtents(ino) {
                if UInt64(e.logical) >= UInt64(keep) { try freeBlocks(e.physical, e.length) }
                else if UInt64(e.logical) + UInt64(e.length) > UInt64(keep) {
                    let k = keep - e.logical
                    try freeBlocks(e.physical + UInt64(k), e.length - k)
                    kept.append(Extent(logical: e.logical, length: k, physical: e.physical, initialized: e.initialized))
                } else { kept.append(e) }
            }
            for b in try extentTreeBlocks(ino) { try freeBlocks(b, 1) }
            let meta = try writeExtentTree(n, &raw, kept, group: group(ofInode: n))
            blocks = UInt64(kept.reduce(0) { $0 + $1.length }) + UInt64(meta)
            if keep > 0, let e = extentCovering(kept, keep - 1)?.extent, e.initialized { tailBlock = e.physical + UInt64(keep - 1 - e.logical) }
        } else {
            try truncateIndirect(&raw, keep)
            blocks = UInt64(try indirectBlockCount(raw))
            if keep > 0 { tailBlock = try indirectBlock(raw, n, keep - 1) }
        }
        if let t = tailBlock, size % bs64 != 0 { try dev.write(offset: t * bs64 + size % bs64, Data(count: bs - Int(size % bs64))) }
        setSize(&raw, ino.type, size); setBlocks(&raw, blocks * bs64 / 512); touch(&raw)
        try putInode(n, &raw)
    }

    // MARK: public file operations, one transaction each

    /// Big writes go through several transactions, each with an extent tree that fits the journal many times over.
    public func write(_ n: UInt32, offset: UInt64, _ data: Data) throws {
        let capacity = journal.map { UInt64(Int($0.last - $0.first) / 8) * UInt64(entriesPerBlock) * bs64 } ?? UInt64.max
        var pos = 0
        while pos < data.count {
            let end = min(data.count, pos + Int(min(capacity, UInt64(Int.max))))
            try transaction { try writeDataInternal(n, offset: offset + UInt64(pos), Data(data[pos..<end]), metadata: false) }
            pos = end
        }
    }
    public func truncate(_ n: UInt32, to size: UInt64) throws { try transaction { try truncateInternal(n, size) } }

    /// After `unlink(keepInode: true)` took the last link: frees the inode and its blocks. No-op while links remain.
    public func release(_ n: UInt32) throws {
        let ino = try inode(n)
        guard ino.links == 0, ino.type != .unknown else { return }
        try transaction { try truncateInternal(n, 0); try freeInode(n) }
    }

    public func setMode(_ n: UInt32, _ perm: UInt16) throws {
        var raw = try rawInode(n)
        try transaction { raw.set16(0, (raw.u16(0) & 0xF000) | (perm & 0o7777)); touch(&raw); try putInode(n, &raw) }
    }

    public func setTimes(_ n: UInt32, access: Date? = nil, modification: Date? = nil, change: Date? = nil) throws {
        var raw = try rawInode(n)
        try transaction {
            if let d = access { raw.set32(0x08, UInt32(clamping: Int(d.timeIntervalSince1970))) }
            if let d = modification { raw.set32(0x10, UInt32(clamping: Int(d.timeIntervalSince1970))) }
            raw.set32(0x0C, change.map { UInt32(clamping: Int($0.timeIntervalSince1970)) } ?? now32())
            try putInode(n, &raw)
        }
    }

    /// Writes everything in flight.
    public func flush() throws { try commit() }
}
