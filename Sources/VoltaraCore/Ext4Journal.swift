import Foundation

/// jbd2 journal of an ext3/4 filesystem. At open, `recover` replays what a crash left behind.
/// Afterwards every `commit` writes one transaction (descriptor(s) + data + commit block) and checkpoints it at once,
/// so between operations the log is clean and a crash can only lose the operation in flight.
struct Ext4Journal {
    let fs: Ext4
    let device: any WritableBlockDevice
    let bs: Int
    let inode: Inode, extents: [Extent]
    let first: UInt32, last: UInt32   // log area [first, last); fast-commit blocks beyond `last` are never touched
    let uuid: Data
    let csumSeed: UInt32
    let layout: Layout
    private(set) var sequence: UInt32   // id of the next transaction

    /// legacy = 8-byte tags (12 with 64-bit block numbers) and the journal uuid after the first tag;
    /// csum3 = 16-byte tags and crc32c on tags, descriptor tails, commit blocks and the superblock.
    enum Layout { case legacy32, legacy64, csum3 }

    static let magic: UInt32 = 0xC03B_3998
    static let descriptor: UInt32 = 1, commitBlock: UInt32 = 2, superblockV2: UInt32 = 4, revoke: UInt32 = 5
    static let escape: UInt32 = 1, sameUUID: UInt32 = 2, lastTag: UInt32 = 8

    init(fs: Ext4, device: any WritableBlockDevice) throws {
        self.fs = fs; self.device = device; bs = Int(fs.blockSize)
        let ino = try fs.inode(try device.read(offset: 1024, length: 1024).u32(0xE0))   // s_journal_inum
        inode = ino; extents = ino.usesExtents ? try fs.extents(ino) : []
        let sb = try device.read(offset: Self.offset(0, ino, extents, bs, device), length: bs)
        guard sb.be32(0) == Self.magic, sb.be32(4) == Self.superblockV2, sb.be32(0xC) == UInt32(bs) else { throw Ext4Error.corrupt("journal superblock") }
        let compat = sb.be32(0x24), incompat = sb.be32(0x28)
        let known: UInt32 = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20   // REVOKE 64BIT ASYNC_COMMIT CSUM_V2 CSUM_V3 FAST_COMMIT
        guard incompat & ~known == 0 else { throw Ext4Error.unsupported("journal features 0x\(String(incompat, radix: 16))") }
        guard compat == 0 else { throw Ext4Error.unsupported("journal checksum v1") }
        guard incompat & 0x8 == 0 else { throw Ext4Error.unsupported("journal checksum v2") }
        layout = incompat & 0x10 != 0 ? .csum3 : incompat & 0x2 != 0 ? .legacy64 : .legacy32
        first = sb.be32(0x14); last = sb.be32(0x10) - sb.be32(0x54)   // s_first, s_maxlen - s_num_fc_blks
        guard first > 0, last > first, last <= sb.be32(0x10) else { throw Ext4Error.corrupt("journal geometry") }
        uuid = Data(sb[0x30..<0x40])
        csumSeed = Crc32c.update(~0, uuid)
        sequence = sb.be32(0x18)
        if layout == .csum3 {
            guard sb.u8(0x50) == 4, Self.sbChecksum(sb) == sb.be32(0xFC) else { throw Ext4Error.corrupt("journal superblock checksum") }
        }
    }

    var tagBytes: Int { switch layout { case .csum3: 16; case .legacy64: 12; case .legacy32: 8 } }
    var tailBytes: Int { layout == .csum3 ? 4 : 0 }

    func wrap(_ b: UInt32) -> UInt32 { b >= last ? first : b }

    /// Device offset of journal block `i`, through the journal inode's block map.
    static func offset(_ i: UInt32, _ inode: Inode, _ extents: [Extent], _ bs: Int, _ device: any WritableBlockDevice) throws -> UInt64 {
        guard let off = try inode.physicalOffset(logical: i, of: inode, extents: extents, blockSize: UInt32(bs), read: { try device.read(offset: $0, length: bs) }) else { throw Ext4Error.corrupt("journal block \(i) unmapped") }
        return off
    }

    func read(_ i: UInt32) throws -> Data { try device.read(offset: Self.offset(i, inode, extents, bs, device), length: bs) }
    func write(_ i: UInt32, _ data: Data) throws { try device.write(offset: Self.offset(i, inode, extents, bs, device), data) }

    static func sbChecksum(_ sb: Data) -> UInt32 {   // crc32c over the 1024-byte superblock with s_checksum zeroed
        var d = Data(sb.prefix(1024)); d.setBE32(0xFC, 0)
        return Crc32c.update(~0, d)
    }

    func writeSuperblock(_ sb: Data) throws {
        var d = sb
        if layout == .csum3 { d.set8(0x50, 4); d.setBE32(0xFC, 0); d.setBE32(0xFC, Self.sbChecksum(d)) }
        try write(0, d)
    }

    // MARK: replay

    /// Replays every complete transaction in the log and marks it clean. Returns how many.
    mutating func recover() throws -> Int {
        var nextBlock = try read(0).be32(0x1C)   // s_start: 0 = nothing to replay
        guard nextBlock != 0 else { return 0 }
        var applied = 0, nextCommit = sequence, scanned: UInt32 = 0
        var revoked: Set<UInt64> = []
        scan: while scanned < last - first {
            let b = try read(nextBlock); nextBlock = wrap(nextBlock + 1); scanned += 1
            switch b.be32(4) {
            case Self.descriptor:
                guard tailChecksumOK(b) else { break scan }   // a stale descriptor: the live log ends here
                var o = 12
                while o + tagBytes <= bs - tailBytes {
                    let (blocknr, flags) = tag(b, o)
                    let tagOffset = o
                    o += tagBytes
                    if flags & Self.sameUUID == 0 { o += 16 }
                    let data = try read(nextBlock); nextBlock = wrap(nextBlock + 1); scanned += 1
                    if !revoked.contains(blocknr) {
                        guard tagChecksumOK(b, tagOffset, data, nextCommit) else { throw Ext4Error.corrupt("journal tag for block \(blocknr)") }
                        var d = data
                        if flags & Self.escape != 0, d.be32(0) == 0 { d.setBE32(0, Self.magic) }
                        try device.write(offset: blocknr * UInt64(bs), d)
                    }
                    if flags & Self.lastTag != 0 { break }
                }
            case Self.commitBlock:
                guard b.be32(8) == nextCommit else { break scan }   // an older or newer commit: nothing more to replay
                guard commitChecksumOK(b) else { throw Ext4Error.corrupt("journal commit \(nextCommit) checksum") }
                applied += 1; nextCommit += 1; revoked = []
            case Self.revoke:
                guard tailChecksumOK(b) else { throw Ext4Error.corrupt("journal revoke block checksum") }
                let count = Int(b.be32(0xC)), w = layout == .legacy32 ? 4 : 8
                for o in stride(from: 16, to: min(count, bs - tailBytes), by: w) {
                    revoked.insert(w == 4 ? UInt64(b.be32(o)) : UInt64(b.be32(o + 4)) << 32 | UInt64(b.be32(o)))
                }
            default:
                break scan   // uninitialized or fast-commit block: the live log ends here
            }
        }
        var sb = try read(0)
        sb.setBE32(0x18, nextCommit); sb.setBE32(0x1C, 0); sb.setBE32(0x20, 0)   // sequence, s_start = 0 (clean), errno
        try writeSuperblock(sb)
        sequence = nextCommit
        return applied
    }

    private func tag(_ d: Data, _ o: Int) -> (block: UInt64, flags: UInt32) {
        switch layout {
        case .csum3: (UInt64(d.be32(o)) | UInt64(d.be32(o + 8)) << 32, d.be32(o + 4))
        case .legacy64: (UInt64(d.be32(o)) | UInt64(d.be32(o + 8)) << 32, d.be32(o + 4))
        case .legacy32: (UInt64(d.be32(o)), d.be32(o + 4))
        }
    }

    private func tailChecksumOK(_ b: Data) -> Bool {
        layout != .csum3 || { var d = b; let stored = d.be32(bs - 4); d.setBE32(bs - 4, 0); return stored == Crc32c.update(csumSeed, d) }()
    }

    private func tagChecksumOK(_ d: Data, _ tagOffset: Int, _ data: Data, _ seq: UInt32) -> Bool {
        layout != .csum3 || d.be32(tagOffset + 12) == Crc32c.update(Crc32c.update(csumSeed, be32: seq), data)
    }

    private func commitChecksumOK(_ b: Data) -> Bool {
        layout != .csum3 || { var d = b; let stored = d.be32(0x10); d.setBE32(0x10, 0); return stored == Crc32c.update(csumSeed, d) }()
    }

    // MARK: commit

    /// Journals `blocks`, commits, then checkpoints them to their home locations. `blocks` are whole blocks, unique.
    mutating func commit(_ blocks: [(UInt64, Data)]) throws {
        let entries = try writeTransaction(blocks)
        try checkpoint(entries)
    }

    /// Descriptor(s), data, commit block; the log then points at the transaction until `checkpoint`.
    /// Returns the entries as stored (escaped).
    mutating func writeTransaction(_ blocks: [(UInt64, Data)]) throws -> [(block: UInt64, flags: UInt32, data: Data)] {
        let entries: [(block: UInt64, flags: UInt32, data: Data)] = blocks.map { nr, data in
            var d = data
            var flags: UInt32 = 0
            if d.be32(0) == Self.magic { flags |= Self.escape; d.setBE32(0, 0) }   // a block that looks like a journal header is stored escaped
            return (nr, flags, d)
        }
        let perDescriptor = (bs - 12 - tailBytes - (layout == .csum3 ? 0 : 16)) / tagBytes
        let descriptors = (entries.count + perDescriptor - 1) / perDescriptor
        guard entries.count + descriptors + 1 <= Int(last - first) else { throw Ext4Error.unsupported("operation needs \(entries.count) metadata blocks, the journal holds \(last - first)") }
        var out: [(UInt32, Data)] = []
        var pos = first
        var i = 0
        while i < entries.count {
            let n = min(perDescriptor, entries.count - i)
            var desc = Data(count: bs)
            desc.setBE32(0, Self.magic); desc.setBE32(4, Self.descriptor); desc.setBE32(8, sequence)
            var o = 12
            for k in 0..<n {
                let e = entries[i + k]
                let lo = UInt32(truncatingIfNeeded: e.block), hi = UInt32(truncatingIfNeeded: e.block >> 32)
                var flags = e.flags | (k == n - 1 ? Self.lastTag : 0)
                switch layout {
                case .csum3:
                    desc.setBE32(o, lo); desc.setBE32(o + 4, flags); desc.setBE32(o + 8, hi)
                    desc.setBE32(o + 12, Crc32c.update(Crc32c.update(csumSeed, be32: sequence), e.data))
                case .legacy64:
                    flags |= k > 0 ? Self.sameUUID : 0
                    desc.setBE32(o, lo); desc.setBE32(o + 4, flags); desc.setBE32(o + 8, hi)
                case .legacy32:
                    flags |= k > 0 ? Self.sameUUID : 0
                    desc.setBE32(o, lo); desc.setBE32(o + 4, flags)
                }
                o += tagBytes
                if layout != .csum3, k == 0 { desc.replaceSubrange(o..<o + 16, with: uuid); o += 16 }
            }
            if layout == .csum3 { desc.setBE32(bs - 4, Crc32c.update(csumSeed, desc)) }
            out.append((pos, desc)); pos = wrap(pos + 1)
            for k in 0..<n { out.append((pos, entries[i + k].data)); pos = wrap(pos + 1) }
            i += n
        }
        var commit = Data(count: bs)
        commit.setBE32(0, Self.magic); commit.setBE32(4, Self.commitBlock); commit.setBE32(8, sequence)
        if layout == .csum3 {
            commit.set8(0xC, 4); commit.set8(0xD, 4)   // h_chksum_type = crc32c, h_chksum_size = 4
            commit.setBE32(0x10, Crc32c.update(csumSeed, commit))
        }
        out.append((pos, commit))
        for (b, d) in out { try write(b, d) }
        var sb = try read(0)
        sb.setBE32(0x18, sequence); sb.setBE32(0x1C, first)   // the tail points at the uncheckpointed transaction
        try writeSuperblock(sb)
        return entries
    }

    /// Copies a written transaction to its home locations; the log is clean afterwards.
    mutating func checkpoint(_ entries: [(block: UInt64, flags: UInt32, data: Data)]) throws {
        for e in entries { try device.write(offset: e.block * UInt64(bs), e.data) }
        var sb = try read(0)
        sequence += 1
        sb.setBE32(0x18, sequence); sb.setBE32(0x1C, 0)
        try writeSuperblock(sb)
    }
}
