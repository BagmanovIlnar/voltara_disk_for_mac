import Foundation

/// Read-write ext2/3/4. Each public operation ends in `commit()`: one journal transaction (a plain flush on ext2).
/// Metadata blocks touched by an operation stay in `cache` until then; file data is written to the device before it (ordered mode).
/// Not thread-safe — the owner serializes.
public final class Ext4Writer {
    public let fs: Ext4
    let dev: any WritableBlockDevice
    let bs: Int
    let now: () -> Date
    public private(set) var transactions = 0
    /// Transactions replayed from the journal at open (a crash before us).
    public let recoveredTransactions: Int
    /// Tests only: stop right after the commit block, as a crash would.
    var crashAfterCommit = false

    var sb: Data, gdt: Data
    var sbDirty = false, gdtDirty = false
    var dirtyGroups: Set<UInt32> = []
    var cache: [UInt64: Data] = [:]
    var dirty: [UInt64] = []
    var journal: Ext4Journal?

    let descSize: Int
    let wantExtraIsize: UInt16
    let hasExtents: Bool   // the filesystem feature: new inodes get an extent tree
    static let needsRecovery: UInt32 = 0x4   // incompat feature bit, set while mounted read-write

    public init(device: any WritableBlockDevice, now: @escaping () -> Date = Date.init) throws {
        fs = try Ext4(device: device)
        dev = device; bs = Int(fs.blockSize); self.now = now
        descSize = Int(fs.descSize)
        var recovered = 0
        if fs.hasJournal {
            var j = try Ext4Journal(fs: fs, device: device)
            recovered = try j.recover()
            journal = j
        }
        recoveredTransactions = recovered
        sb = try device.read(offset: 1024, length: 1024)   // after recovery: it may have changed
        gdt = try device.read(offset: UInt64(fs.firstDataBlock + 1) * UInt64(bs), length: Int(fs.groups) * descSize)
        wantExtraIsize = max(sb.u16(0x15C), sb.u16(0x15E))   // s_min_extra_isize, s_want_extra_isize
        hasExtents = sb.u32(0x60) & 0x40 != 0
        sb.set32(0x60, sb.u32(0x60) | Self.needsRecovery)   // mounted read-write
        sb.set32(0x2C, UInt32(now().timeIntervalSince1970))   // s_mtime
        try writeSuperblock()
    }

    /// Cleanly unmounted: nothing in flight, journal clean, needs-recovery cleared.
    public func close() throws {
        try commit()
        sb.set32(0x60, sb.u32(0x60) & ~Self.needsRecovery)
        sb.set32(0x30, UInt32(now().timeIntervalSince1970))   // s_wtime
        try writeSuperblock()
    }

    // MARK: transaction machinery

    /// Runs one operation: everything it staged is committed together, or dropped together when it fails half-way.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        let sb0 = sb, gdt0 = gdt, wasDirty = (sbDirty, gdtDirty, dirtyGroups)
        do {
            let r = try body()
            try commit()
            return r
        } catch {
            sb = sb0; gdt = gdt0; sbDirty = wasDirty.0; gdtDirty = wasDirty.1; dirtyGroups = wasDirty.2
            cache.removeAll(); dirty.removeAll()
            throw error
        }
    }

    func block(_ n: UInt64) throws -> Data { try cache[n] ?? dev.read(offset: n * UInt64(bs), length: bs) }

    /// Replaces a whole metadata block in the current transaction.
    func put(_ n: UInt64, _ data: Data) {
        precondition(data.count == bs, "block \(n): \(data.count) bytes")
        if cache[n] == nil { dirty.append(n) }
        cache[n] = data
    }

    /// A block being repurposed: its cached content must not be written back.
    func discard(_ n: UInt64) {
        if cache[n] != nil { cache[n] = nil; dirty.removeAll { $0 == n } }
    }

    /// Writes everything in flight: the journal first, then the home locations. Nothing changed — nothing done.
    public func commit() throws {
        if gdtDirty {
            for g in dirtyGroups { sealGroupDesc(g) }
            let start = UInt64(fs.firstDataBlock + 1) * UInt64(bs)
            for (n, o) in stride(from: 0, to: gdt.count, by: bs).enumerated() {
                let blockNo = start / UInt64(bs) + UInt64(n), end = min(o + bs, gdt.count)
                var b = try block(blockNo)
                b.replaceSubrange(0..<end - o, with: gdt[o..<end])
                put(blockNo, b)
            }
        }
        if sbDirty {
            if fs.hasMetadataCsum { sb.set32(0x3FC, 0); sb.set32(0x3FC, Crc32c.checksum(Data(sb.prefix(0x3FC)))) }
            let blockNo = UInt64(1024 / bs)
            var b = try block(blockNo)
            b.replaceSubrange(1024 - Int(blockNo) * bs..<1024 - Int(blockNo) * bs + 1024, with: sb)
            put(blockNo, b)
        }
        guard !dirty.isEmpty else { return }
        let blocks = dirty.compactMap { n in cache[n].map { (n, $0) } }
        if journal != nil {
            let entries = try journal!.writeTransaction(blocks)
            if crashAfterCommit { cache.removeAll(); dirty.removeAll(); throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "simulated crash after commit"]) }
            try journal!.checkpoint(entries)
        } else { for (n, d) in blocks { try dev.write(offset: n * UInt64(bs), d) } }
        cache.removeAll(); dirty.removeAll()
        sbDirty = false; gdtDirty = false; dirtyGroups = []
        transactions += 1
    }

    /// Superblock straight to disk (mount/unmount marks are not journaled).
    func writeSuperblock() throws {
        if fs.hasMetadataCsum { sb.set32(0x3FC, 0); sb.set32(0x3FC, Crc32c.checksum(Data(sb.prefix(0x3FC)))) }
        let blockNo = UInt64(1024 / bs)
        var b = try block(blockNo)
        b.replaceSubrange(1024 - Int(blockNo) * bs..<1024 - Int(blockNo) * bs + 1024, with: sb)
        try dev.write(offset: blockNo * UInt64(bs), b)
    }

    func sealGroupDesc(_ g: UInt32) {
        let o = Int(g) * descSize
        gdt.set16(o + 0x1E, 0)
        gdt.set16(o + 0x1E, UInt16(truncatingIfNeeded: Crc32c.update(Crc32c.update(fs.csumSeed, le32: g), Data(gdt[o..<o + descSize]))))
    }

    // MARK: superblock and group descriptors

    public var freeBlocks: UInt64 { let v = UInt64(sb.u32(0x0C)); return fs.has64Bit ? v | UInt64(sb.u32(0x158)) << 32 : v }
    public var freeInodes: UInt32 { sb.u32(0x10) }

    // Group descriptor fields. In 64-bit descriptors the high halves sit 0x20 after the low ones, except bg_itable_unused_hi (0x32).
    func gd32(_ g: UInt32, _ off: Int) -> UInt64 {
        let o = Int(g) * descSize
        return UInt64(gdt.u32(o + off)) | (fs.has64Bit ? UInt64(gdt.u32(o + off + 0x20)) << 32 : 0)
    }
    func gd16(_ g: UInt32, _ off: Int) -> UInt32 {
        let o = Int(g) * descSize
        return UInt32(gdt.u16(o + off)) | (fs.has64Bit ? UInt32(gdt.u16(o + (off == 0x1C ? 0x32 : off + 0x20))) << 16 : 0)
    }
    func setGd32(_ g: UInt32, _ off: Int, _ v: UInt64) {
        let o = Int(g) * descSize
        gdt.set32(o + off, UInt32(truncatingIfNeeded: v))
        if fs.has64Bit { gdt.set32(o + off + 0x20, UInt32(truncatingIfNeeded: v >> 32)) }
        gdtDirty = true; dirtyGroups.insert(g)
    }
    func setGd16(_ g: UInt32, _ off: Int, _ v: UInt32) {
        let o = Int(g) * descSize
        gdt.set16(o + off, UInt16(truncatingIfNeeded: v))
        if fs.has64Bit { gdt.set16(o + (off == 0x1C ? 0x32 : off + 0x20), UInt16(truncatingIfNeeded: v >> 16)) }
        gdtDirty = true; dirtyGroups.insert(g)
    }
    /// Bitmap checksums: block lo/hi at 0x18/0x38, inode lo/hi at 0x1A/0x3A.
    func setBitmapChecksum(_ g: UInt32, block: Bool, _ csum: UInt32) {
        let o = Int(g) * descSize
        gdt.set16(o + (block ? 0x18 : 0x1A), UInt16(truncatingIfNeeded: csum))
        if descSize >= 64 { gdt.set16(o + (block ? 0x38 : 0x3A), UInt16(truncatingIfNeeded: csum >> 16)) }
        gdtDirty = true; dirtyGroups.insert(g)
    }

    func markSb() { sbDirty = true }

    // MARK: inodes

    var inodesPerBlock: Int { bs / Int(fs.inodeSize) }

    func inodeTableSlot(_ n: UInt32) -> (block: UInt64, offset: Int) {
        let g = (n - 1) / fs.inodesPerGroup, idx = (n - 1) % fs.inodesPerGroup
        return (gd32(g, 8) + UInt64(idx / UInt32(inodesPerBlock)), Int(idx % UInt32(inodesPerBlock)) * Int(fs.inodeSize))
    }

    func rawInode(_ n: UInt32) throws -> Data { let s = inodeTableSlot(n); return Data(try block(s.block)[s.offset..<s.offset + Int(fs.inodeSize)]) }

    func inode(_ n: UInt32) throws -> Inode { Inode(id: n, raw: try rawInode(n), hugeFile: fs.hasHugeFile) }

    /// Stores an inode in its table block (part of the transaction) with a fresh checksum.
    func putInode(_ n: UInt32, _ raw: inout Data) throws {
        if fs.hasMetadataCsum {
            raw.set16(0x7C, 0)
            let hasHi = fs.inodeSize > 128 && raw.u16(0x80) >= 4   // i_checksum_hi exists once i_extra_isize covers it
            if hasHi { raw.set16(0x82, 0) }
            let c = Crc32c.update(Crc32c.update(Crc32c.update(fs.csumSeed, le32: n), le32: raw.u32(0x64)), raw)
            raw.set16(0x7C, UInt16(truncatingIfNeeded: c))
            if hasHi { raw.set16(0x82, UInt16(truncatingIfNeeded: c >> 16)) }
        }
        let s = inodeTableSlot(n)
        var b = try block(s.block)
        b.replaceSubrange(s.offset..<s.offset + raw.count, with: raw)
        put(s.block, b)
    }

    // MARK: allocation

    func group(ofBlock b: UInt64) -> UInt32 { UInt32((b - UInt64(fs.firstDataBlock)) / UInt64(fs.blocksPerGroup)) }
    func group(ofInode n: UInt32) -> UInt32 { (n - 1) / fs.inodesPerGroup }
    func blocksInGroup(_ g: UInt32) -> UInt32 {
        UInt32(min(UInt64(fs.blocksPerGroup), fs.blockCount + UInt64(fs.firstDataBlock) - UInt64(g) * UInt64(fs.blocksPerGroup)))
    }

    /// Longest run of free blocks (at most `max`), `group` first then the others. At least one block or `ENOSPC`.
    func allocBlocks(group hint: UInt32, max: UInt32) throws -> (start: UInt64, count: UInt32) {
        for k in 0..<fs.groups {
            let g = (hint + k) % fs.groups
            guard gd16(g, 0xC) > 0 else { continue }
            let n = Int(blocksInGroup(g))
            var bitmap = try block(gd32(g, 0))
            var runStart = -1, runLen: UInt32 = 0, best: (Int, UInt32)?
            func endRun() { if runLen > (best?.1 ?? 0) { best = (runStart, runLen) }; runStart = -1; runLen = 0 }
            scan: for byte in 0..<(n + 7) / 8 {
                let v = bitmap.u8(byte)
                if v == 0xFF { endRun(); continue }
                for bit in 0..<8 {
                    let i = byte * 8 + bit
                    if i >= n { break scan }
                    if v & (1 << UInt8(bit)) == 0 {
                        if runLen == 0 { runStart = i }
                        runLen += 1
                        if runLen == max { endRun(); break scan }
                    } else { endRun() }
                }
            }
            endRun()
            guard let (startBit, count) = best else { throw Ext4Error.corrupt("block bitmap disagrees with group \(g)") }
            for i in startBit..<startBit + Int(count) { bitmap.set8(i / 8, bitmap.u8(i / 8) | (1 << UInt8(i % 8))) }
            let start = UInt64(fs.firstDataBlock) + UInt64(g) * UInt64(fs.blocksPerGroup) + UInt64(startBit)
            put(gd32(g, 0), bitmap)
            for i in 0..<UInt64(count) { discard(start + i) }
            setBitmapChecksum(g, block: true, Crc32c.update(fs.csumSeed, bitmap))
            setGd16(g, 0xC, gd16(g, 0xC) - count)
            let v = freeBlocks - UInt64(count)
            sb.set32(0x0C, UInt32(truncatingIfNeeded: v)); if fs.has64Bit { sb.set32(0x158, UInt32(truncatingIfNeeded: v >> 32)) }
            markSb()
            return (start, count)
        }
        throw POSIXError(.ENOSPC)
    }

    func freeBlocks(_ start: UInt64, _ count: UInt32) throws {
        var i: UInt32 = 0
        while i < count {
            let g = group(ofBlock: start + UInt64(i))
            let first = UInt64(fs.firstDataBlock) + UInt64(g) * UInt64(fs.blocksPerGroup)
            let bit = Int(start + UInt64(i) - first)
            let n = Int(min(UInt64(count - i), UInt64(fs.blocksPerGroup) - UInt64(bit)))
            var bitmap = try block(gd32(g, 0))
            for b in bit..<bit + n {
                guard bitmap.u8(b / 8) & (1 << UInt8(b % 8)) != 0 else { throw Ext4Error.corrupt("freeing free block \(first + UInt64(b))") }
                bitmap.set8(b / 8, bitmap.u8(b / 8) & ~(1 << UInt8(b % 8)))
                discard(first + UInt64(b))
            }
            put(gd32(g, 0), bitmap)
            setBitmapChecksum(g, block: true, Crc32c.update(fs.csumSeed, bitmap))
            setGd16(g, 0xC, gd16(g, 0xC) + UInt32(n))
            i += UInt32(n)
        }
        let v = freeBlocks + UInt64(count)
        sb.set32(0x0C, UInt32(truncatingIfNeeded: v)); if fs.has64Bit { sb.set32(0x158, UInt32(truncatingIfNeeded: v >> 32)) }
        markSb()
    }

    /// Lowest free inode, `group` first then the others; links = 1. `ENOSPC` when full.
    func allocInode(group hint: UInt32) throws -> UInt32 {
        for k in 0..<fs.groups {
            let g = (hint + k) % fs.groups
            guard gd16(g, 0xE) > 0 else { continue }
            var bitmap = try block(gd32(g, 4))
            let n = Int(fs.inodesPerGroup)
            guard let i = (0..<n).first(where: { bitmap.u8($0 / 8) & (1 << UInt8($0 % 8)) == 0 }) else { throw Ext4Error.corrupt("inode bitmap disagrees with group \(g)") }
            bitmap.set8(i / 8, bitmap.u8(i / 8) | (1 << UInt8(i % 8)))
            put(gd32(g, 4), bitmap)
            setBitmapChecksum(g, block: false, Crc32c.update(fs.csumSeed, Data(bitmap.prefix(n / 8 + (n % 8 == 0 ? 0 : 1)))))
            setGd16(g, 0xE, gd16(g, 0xE) - 1)
            setGd16(g, 0x1C, min(gd16(g, 0x1C), UInt32(n - i - 1)))   // bg_itable_unused: unused inodes at the end of the table
            sb.set32(0x10, sb.u32(0x10) - 1)
            markSb()
            return g * fs.inodesPerGroup + UInt32(i) + 1
        }
        throw POSIXError(.ENOSPC)
    }

    func freeInode(_ n: UInt32) throws {
        let g = group(ofInode: n), i = Int((n - 1) % fs.inodesPerGroup)
        var bitmap = try block(gd32(g, 4))
        guard bitmap.u8(i / 8) & (1 << UInt8(i % 8)) != 0 else { throw Ext4Error.corrupt("freeing free inode \(n)") }
        bitmap.set8(i / 8, bitmap.u8(i / 8) & ~(1 << UInt8(i % 8)))
        put(gd32(g, 4), bitmap)
        let count = Int(fs.inodesPerGroup)
        setBitmapChecksum(g, block: false, Crc32c.update(fs.csumSeed, Data(bitmap.prefix(count / 8 + (count % 8 == 0 ? 0 : 1)))))
        setGd16(g, 0xE, gd16(g, 0xE) + 1)
        let lastUsed = (0..<count).reversed().first { bitmap.u8($0 / 8) & (1 << UInt8($0 % 8)) != 0 } ?? -1
        setGd16(g, 0x1C, UInt32(count - lastUsed - 1))
        sb.set32(0x10, sb.u32(0x10) + 1)
        markSb()
    }
}
