import Foundation

public enum Ext4Error: Error, CustomStringConvertible, Equatable, Sendable {
    case notExt4(String)      // probe: not an ext2/3/4 volume → FSKit `.notRecognized`
    case corrupt(String)      // ext, but malformed → `.recognized`
    case unsupported(String)  // ext, but features we cannot read → `.recognized`
    case notFound(String)
    case notDirectory(String)

    public var description: String {
        switch self {
        case .notExt4(let why): "not ext2/3/4: \(why)"
        case .corrupt(let why): "corrupt: \(why)"
        case .unsupported(let why): "unsupported: \(why)"
        case .notFound(let path): "no such entry: \(path)"
        case .notDirectory(let path): "not a directory: \(path)"
        }
    }
}

public enum FileType: UInt8, Sendable {
    case unknown = 0, regular = 1, directory = 2, charDevice = 3, blockDevice = 4, fifo = 5, socket = 6, symlink = 7

    init(mode: UInt16) {
        self = switch mode & 0xF000 {
        case 0x8000: .regular
        case 0x4000: .directory
        case 0xA000: .symlink
        case 0x2000: .charDevice
        case 0x6000: .blockDevice
        case 0x1000: .fifo
        case 0xC000: .socket
        default: .unknown
        }
    }
}

public struct DirEntry: Sendable, Equatable {
    public let inode: UInt32
    public let name: [UInt8]
    public var type: FileType
    public var nameString: String { String(decoding: name, as: UTF8.self) }
    public init(inode: UInt32, name: [UInt8], type: FileType) { self.inode = inode; self.name = name; self.type = type }
}

public struct Inode: Sendable {
    public let id: UInt32
    public let mode: UInt16
    public let type: FileType
    public let size: UInt64
    public let links: UInt16
    public let flags: UInt32
    public let uid: UInt32, gid: UInt32
    public let accessed: Date, modified: Date, changed: Date, created: Date   // created = crtime, epoch if absent
    let blocks512: UInt64   // i_blocks, 512-byte sectors
    let fileAcl: UInt32
    let iBlock: Data        // 60 bytes: extent tree root, indirect pointers, or fast-symlink target

    init(id: UInt32, raw: Data, hugeFile: Bool) {
        precondition(raw.count >= 128)
        self.id = id
        mode = raw.u16(0)
        type = FileType(mode: mode)
        size = UInt64(raw.u32(4)) | ((hugeFile && type == .regular) ? UInt64(raw.u32(0x6C)) << 32 : 0)
        links = raw.u16(0x1A)
        flags = raw.u32(0x20)
        uid = UInt32(raw.u16(2)) | UInt32(raw.u16(0x78)) << 16
        gid = UInt32(raw.u16(0x18)) | UInt32(raw.u16(0x7A)) << 16
        accessed = Date(timeIntervalSince1970: TimeInterval(raw.u32(8)))
        modified = Date(timeIntervalSince1970: TimeInterval(raw.u32(0x10)))
        changed = Date(timeIntervalSince1970: TimeInterval(raw.u32(0x0C)))
        created = Date(timeIntervalSince1970: TimeInterval(raw.count >= 0x98 && raw.u16(0x80) >= 0x14 ? raw.u32(0x90) : 0))   // i_crtime, present when i_extra_isize >= 0x14
        blocks512 = UInt64(raw.u32(0x1C)) | UInt64(raw.u16(0x74)) << 32
        fileAcl = raw.u32(0x68)
        iBlock = Data(raw[0x28..<0x64])
    }

    public var allocatedBytes: UInt64 { blocks512 * 512 }
    public var isDirectory: Bool { type == .directory }
    public var isSymlink: Bool { type == .symlink }
    public var isRegular: Bool { type == .regular }
    var usesExtents: Bool { flags & 0x8_0000 != 0 }      // EXT4_EXTENTS_FL
    public var isIndexedDir: Bool { flags & 0x1_000 != 0 }  // EXT4_INDEX_FL (htree)

    /// nil for a hole / preallocated (uninitialized) block.
    func physicalOffset(logical lb: UInt32, of ino: Inode, extents: [Extent], blockSize: UInt32, read: (UInt64) throws -> Data) throws -> UInt64? {
        if ino.usesExtents {
            for e in extents where lb >= e.logical && lb < e.logical + e.length {
                return e.initialized ? e.physical.clampedPlus(UInt64(lb - e.logical)).clampedTimes(blockSize) : nil
            }
            return nil
        }
        // ponytail: legacy indirect blocks (ext2/3) are re-read per block; cache the map if ext3 speed ever matters
        func ptr(_ p: UInt32) -> UInt64? { p == 0 ? nil : UInt64(p).clampedTimes(blockSize) }
        if lb < 12 { return ptr(ino.iBlock.u32(Int(lb) * 4)) }
        let ppb = UInt64(blockSize / 4)
        var n = UInt64(lb) - 12, depth = 1
        if n >= ppb { n -= ppb; depth = 2 }
        if n >= ppb * ppb { n -= ppb * ppb; depth = 3 }
        var p = ino.iBlock.u32((11 + depth) * 4)
        for level in stride(from: depth, through: 1, by: -1) {
            guard let block = ptr(p) else { return nil }
            var stride: UInt64 = 1
            for _ in 1..<level { stride *= ppb }
            p = try read(block).u32(Int(n / stride) * 4)
            n %= stride
        }
        return ptr(p)
    }
}

struct Extent: Equatable {
    let logical: UInt32   // first logical block
    let length: UInt32    // in blocks
    let physical: UInt64  // first physical block
    let initialized: Bool // false = preallocated, reads as zeros
}

/// Read-only ext2/3/4 reader. Immutable and `Sendable`: share one instance freely.
public struct Ext4: Sendable {
    public static let fsTypeName = "ext4"   // FSKit FSShortName / statfs f_fstypename
    public let device: any BlockDevice
    public let volumeName: String
    public let uuidString: String   // blkid-style, raw byte order
    public let blockSize: UInt32
    public let blockCount: UInt64
    public let freeBlockCount: UInt64, freeInodeCount: UInt32, reservedBlockCount: UInt64   // as of the last mount (read-only: never refreshed)
    public let hasJournal: Bool
    public let inodeSize: UInt32
    /// Journal needs replay (unclean unmount). We read anyway; data may be stale.
    public let needsRecovery: Bool

    public let inodesCount: UInt32
    let firstDataBlock: UInt32, blocksPerGroup: UInt32, inodesPerGroup: UInt32, descSize: UInt32
    let hasFiletype: Bool, hasHugeFile: Bool, has64Bit: Bool
    /// crc32c seed for every checksum below the superblock (`metadata_csum_seed` feature), 0 when checksums are off.
    public let csumSeed: UInt32
    public var hasMetadataCsum: Bool { csumSeed != 0 }
    /// Block groups on the device: ceil((blocks + first_data_block) / blocks_per_group).
    public var groups: UInt32 {
        let bpg = UInt64(blocksPerGroup)
        return UInt32((blockCount + UInt64(firstDataBlock) + bpg - 1) / bpg)
    }

    public init(device: any BlockDevice) throws {
        self.device = device
        let sb = try device.read(offset: 1024, length: 1024)
        guard sb.u16(0x38) == 0xEF53 else { throw Ext4Error.notExt4("bad magic") }
        let logBlock = sb.u32(0x18)
        guard logBlock <= 6 else { throw Ext4Error.corrupt("log block size \(logBlock)") }
        blockSize = 1024 << logBlock
        let incompat = sb.u32(0x60), roCompat = sb.u32(0x64)
        // Readable incompat bits: FILETYPE RECOVER EXTENTS 64BIT MMP FLEX_BG EA_INODE CSUM_SEED LARGEDIR READONLY ORPHAN_FILE
        let readable: UInt32 = 0x2 | 0x4 | 0x40 | 0x80 | 0x100 | 0x200 | 0x400 | 0x2000 | 0x4000 | 0x40000 | 0x80000
        guard incompat & ~readable == 0 else { throw Ext4Error.unsupported("incompat features 0x\(String(incompat, radix: 16))") }
        guard roCompat & 0x200 == 0 else { throw Ext4Error.unsupported("bigalloc") }   // cluster-based layout
        has64Bit = incompat & 0x80 != 0
        hasFiletype = incompat & 0x2 != 0
        hasHugeFile = roCompat & 0x8 != 0
        needsRecovery = incompat & 0x4 != 0 || sb.u16(0x3A) != 1
        inodesCount = sb.u32(0)
        blocksPerGroup = sb.u32(0x20)
        inodesPerGroup = sb.u32(0x28)
        firstDataBlock = sb.u32(0x14)
        guard inodesCount > 0, blocksPerGroup > 0, inodesPerGroup > 0 else { throw Ext4Error.corrupt("group geometry") }
        inodeSize = sb.u32(0x4C) >= 1 ? UInt32(sb.u16(0x58)) : 128
        guard inodeSize >= 128, inodeSize.nonzeroBitCount == 1 else { throw Ext4Error.corrupt("inode size \(inodeSize)") }
        descSize = has64Bit ? max(UInt32(sb.u16(0xFE)), 64) : 32
        guard descSize <= 1024 else { throw Ext4Error.corrupt("desc size \(descSize)") }
        blockCount = UInt64(sb.u32(4)) | UInt64(sb.u32(0x150)) << 32
        freeBlockCount = UInt64(sb.u32(0x0C)) | (has64Bit ? UInt64(sb.u32(0x158)) << 32 : 0)
        reservedBlockCount = UInt64(sb.u32(8)) | (has64Bit ? UInt64(sb.u32(0x154)) << 32 : 0)
        freeInodeCount = sb.u32(0x10)
        hasJournal = sb.u32(0x5C) & 0x8 != 0
        volumeName = String(decoding: (0..<16).map { sb.u8(0x78 + $0) }.prefix(while: { $0 != 0 }), as: UTF8.self)
        csumSeed = roCompat & 0x400 != 0 ? sb.u32(0x270) : 0   // RO_COMPAT_METADATA_CSUM → s_checksum_seed
        let hex = (0..<16).map { String(format: "%02x", sb.u8(0x68 + $0)) }.joined()
        uuidString = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }

    public func inode(_ n: UInt32) throws -> Inode {
        guard n >= 1, n <= inodesCount else { throw Ext4Error.corrupt("inode \(n) out of range") }
        let gdt = UInt64(firstDataBlock + 1).clampedTimes(blockSize)
        let gd = try device.read(offset: gdt.clampedPlus(UInt64((n - 1) / inodesPerGroup).clampedTimes(descSize)), length: Int(descSize))
        let table = has64Bit ? UInt64(gd.u32(0x28)) << 32 | UInt64(gd.u32(8)) : UInt64(gd.u32(8))
        let off = table.clampedTimes(blockSize).clampedPlus(UInt64((n - 1) % inodesPerGroup).clampedTimes(inodeSize))
        return Inode(id: n, raw: try device.read(offset: off, length: Int(inodeSize)), hugeFile: hasHugeFile)
    }

    /// Path → inode. Components are matched byte-exact (case-sensitive).
    public func inode(at path: String) throws -> Inode {
        var ino = try inode(2)   // root
        for component in path.split(separator: "/") {
            guard let e = try list(ino).first(where: { $0.name.elementsEqual(component.utf8) }) else { throw Ext4Error.notFound(path) }
            ino = try inode(e.inode)
        }
        return ino
    }

    public func list(_ path: String) throws -> [DirEntry] {
        let ino = try inode(at: path)
        guard ino.type == .directory else { throw Ext4Error.notDirectory(path) }
        return try list(ino)
    }

    /// Entries of a directory, "." and ".." excluded. Linear and htree (indexed) directories alike.
    public func list(_ dir: Inode) throws -> [DirEntry] {
        guard dir.type == .directory else { throw Ext4Error.notDirectory("inode \(dir.id)") }
        let data = try read(dir)
        let bs = Int(blockSize)
        guard data.count % bs == 0 else { throw Ext4Error.corrupt("directory inode \(dir.id) size \(data.count)") }
        var out: [DirEntry] = []
        for b in stride(from: 0, to: data.count, by: bs) {
            // htree index nodes and fully-empty blocks start with a zero inode whose rec_len spans the block: skip.
            if data.u32(b) == 0 && Int(data.u16(b + 4)) >= bs { continue }
            out += try Self.parseDirents(data, from: b, to: b + Self.chainEnd(data, b, bs))
        }
        if !hasFiletype {   // ancient layout: no file_type in dirents, look it up in the inode
            for i in out.indices { out[i].type = try inode(out[i].inode).type }
        }
        return out
    }

    /// Where the dirent chain of a directory block ends: at the block end, or before the 12-byte checksum tail Linux adds to every
    /// directory block (metadata_csum), or before the 8-byte tail of an htree root block.
    static func chainEnd(_ data: Data, _ b: Int, _ bs: Int) -> Int {
        var o = 0
        while o + 8 <= bs {
            let rec = Int(data.u16(b + o + 4))
            guard rec >= 8, rec % 4 == 0, o + rec <= bs else { break }
            o += rec
        }
        return o == bs - 12 || o == bs - 8 ? o : bs
    }

    /// Inode number of `dir`'s ".." entry; the root is its own parent. Block 0 opens with ".", whose rec_len leads to "..".
    public func parent(of dir: Inode) throws -> UInt32 {
        if dir.id == 2 { return 2 }
        let data = try read(dir, offset: 0, length: Int(blockSize))
        let rec = Int(data.u16(4))
        guard rec >= 12, rec + 8 <= data.count, data.u32(rec) != 0 else { throw Ext4Error.corrupt("no .. in inode \(dir.id)") }
        return data.u32(rec)
    }

    /// Linear dirents in `data[from, to)`: deleted entries (inode 0) and "."/".." are skipped.
    static func parseDirents(_ data: Data, from start: Int, to end: Int) throws -> [DirEntry] {
        var out: [DirEntry] = []
        var o = start
        while o + 8 <= end {
            let ino = data.u32(o), rec = Int(data.u16(o + 4)), nameLen = Int(data.u8(o + 6))
            guard rec >= 8, rec % 4 == 0, rec <= end - o, nameLen <= rec - 8 else { throw Ext4Error.corrupt("dirent at \(o)") }
            let isDot = nameLen == 1 && data.u8(o + 8) == 0x2E
            let isDotDot = nameLen == 2 && data.u8(o + 8) == 0x2E && data.u8(o + 9) == 0x2E
            if ino != 0, nameLen > 0, !isDot, !isDotDot {
                out.append(DirEntry(inode: ino, name: (0..<nameLen).map { data.u8(o + 8 + $0) }, type: FileType(rawValue: data.u8(o + 7)) ?? .unknown))
            }
            o += rec
        }
        return out
    }

    /// File/symlink/directory bytes; holes and preallocated extents read as zeros. Clamped to the inode size.
    public func read(_ ino: Inode, offset: UInt64 = 0, length: Int? = nil) throws -> Data {
        guard ino.type == .regular || ino.type == .symlink || ino.type == .directory else { throw Ext4Error.unsupported("special file \(ino.id)") }
        guard offset < ino.size else { return Data() }
        let end = length.map { min(ino.size, offset.clampedPlus(UInt64(max(0, $0)))) } ?? ino.size
        let extents = ino.usesExtents ? try extents(ino) : []
        let read: (UInt64) throws -> Data = { try self.device.read(offset: $0, length: Int(self.blockSize)) }
        var out = Data()
        var pos = offset
        while pos < end {
            let bs = UInt64(blockSize)
            let inBlock = Int(pos % bs)
            let n = min(Int(bs) - inBlock, Int(clamping: end - pos))
            if let phys = try ino.physicalOffset(logical: UInt32(clamping: pos / bs), of: ino, extents: extents, blockSize: blockSize, read: read) {
                out += try device.read(offset: phys + UInt64(inBlock), length: n)
            } else {
                out += Data(count: n)
            }
            pos += UInt64(n)
        }
        return out
    }

    /// Symlink target bytes.
    public func readLink(_ ino: Inode) throws -> [UInt8] {
        guard ino.type == .symlink else { throw Ext4Error.corrupt("inode \(ino.id) is not a symlink") }
        // "fast" symlink: the target lives in i_block and no data blocks are allocated (an external xattr block doesn't count)
        if ino.blocks512 <= (ino.fileAcl == 0 ? 0 : UInt64(blockSize / 512)) {
            return (0..<Int(min(ino.size, 60))).map { ino.iBlock.u8($0) }
        }
        return [UInt8](try read(ino))
    }

    public func read(_ path: String, offset: UInt64 = 0, length: Int? = nil) throws -> Data { try read(try inode(at: path), offset: offset, length: length) }
    public func readLink(_ path: String) throws -> [UInt8] { try readLink(try inode(at: path)) }

    func extents(_ ino: Inode) throws -> [Extent] { try Self.parseExtentTree(root: ino.iBlock, readBlock: { try self.device.read(offset: $0.clampedTimes(self.blockSize), length: Int(self.blockSize)) }) }

    /// Extent tree walk. `root` is the 60-byte `i_block`; `readBlock` fetches child nodes by physical block.
    static func parseExtentTree(root: Data, readBlock: (UInt64) throws -> Data) throws -> [Extent] {
        var out: [Extent] = []
        func node(_ d: Data, _ budget: Int) throws {
            guard budget > 0, d.count >= 12, d.u16(0) == 0xF30A else { throw Ext4Error.corrupt("extent node") }
            let n = Int(d.u16(2)), depth = d.u16(6)
            guard n <= (d.count - 12) / 12 else { throw Ext4Error.corrupt("extent entries \(n)") }
            for i in 0..<n {
                let o = 12 + 12 * i
                if depth == 0 {
                    let logical = d.u32(o), len = d.u16(o + 4) & 0x7FFF
                    let (_, overflow) = logical.addingReportingOverflow(UInt32(len))
                    guard !overflow, len > 0 else { throw Ext4Error.corrupt("extent range") }
                    out.append(Extent(logical: logical, length: UInt32(len), physical: UInt64(d.u16(o + 6)) << 32 | UInt64(d.u32(o + 8)), initialized: d.u16(o + 4) <= 0x7FFF))
                } else {
                    try node(try readBlock(UInt64(d.u16(o + 8)) << 32 | UInt64(d.u32(o + 4))), budget - 1)
                }
            }
        }
        try node(root, 5)
        return out
    }
}
