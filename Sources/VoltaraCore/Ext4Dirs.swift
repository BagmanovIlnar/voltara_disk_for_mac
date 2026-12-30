import Foundation

// MARK: - directories and the namespace; every public operation is one transaction

extension Ext4Writer {
    struct DirListing { var entries: [DirEntry]; var parent: UInt32; var tail: Bool }

    static func checkName(_ name: [UInt8]) throws {
        guard name.count <= 255 else { throw POSIXError(.ENAMETOOLONG) }
        guard !name.isEmpty, !name.contains(0), !name.contains(UInt8(ascii: "/")), name != [46], name != [46, 46] else { throw POSIXError(.EINVAL) }
    }

    /// A directory read through the transaction cache: entries without "." and "..", the ".." inode, whether its blocks carry a checksum tail.
    func dirListing(_ ino: Inode, raw: Data) throws -> DirListing {
        guard ino.isDirectory else { throw POSIXError(.ENOTDIR) }
        let data = try readBlocks(ino, raw: raw)
        guard data.count % bs == 0 else { throw Ext4Error.corrupt("directory inode \(ino.id) size \(ino.size)") }
        var entries: [DirEntry] = [], parent: UInt32?, tail = false
        for b in stride(from: 0, to: data.count, by: bs) {
            if data.u32(b) == 0 && Int(data.u16(b + 4)) >= bs { continue }   // htree index block
            let end = Ext4.chainEnd(data, b, bs)
            if parent == nil { parent = data.u32(b + 12); tail = end == bs - 12 }
            entries += try Ext4.parseDirents(data, from: b, to: b + end)
        }
        return DirListing(entries: entries, parent: parent ?? 2, tail: tail)
    }

    /// Checksum of a directory block, over everything but its 12-byte tail.
    func dirChecksum(_ n: UInt32, _ block: Data) -> UInt32 {
        let gen = (try? rawInode(n).u32(0x64)) ?? 0
        return Crc32c.update(Crc32c.update(Crc32c.update(fs.csumSeed, le32: n), le32: gen), Data(block[0..<bs - 12]))
    }

    /// Rewrites directory `n` to hold exactly `entries` (no "."/".."). Every block gets a checksum tail when the fs has checksums (as Linux does),
    /// otherwise keeps whatever block 0 had. Linear layout: an htree index, if there was one, is dropped (ponytail: half_md4 hashing when big directories matter).
    func writeDirContent(_ n: UInt32, parent: UInt32, _ entries: [DirEntry], tail hadTail: Bool) throws {
        let tail = fs.hasMetadataCsum || hadTail
        let limit = bs - (tail ? 12 : 0)
        var blocks: [Data] = []
        var cur = Data(count: bs), o = 24, lastOff = 12
        cur.set32(0, n); cur.set16(4, 12); cur.set8(6, 1); cur.set8(7, 2); cur.set8(8, 46)                       // "."
        cur.set32(12, parent); cur.set16(16, 12); cur.set8(18, 2); cur.set8(19, 2); cur.set8(20, 46); cur.set8(21, 46)   // ".."
        for e in entries {
            let need = (8 + e.name.count + 3) & ~3
            if o + need > limit {   // full: the last entry absorbs the slack, a new block starts
                cur.set16(lastOff + 4, UInt16(Int(cur.u16(lastOff + 4)) + limit - o))
                blocks.append(cur); cur = Data(count: bs); o = 0; lastOff = 0
            }
            cur.set32(o, e.inode); cur.set16(o + 4, UInt16(need)); cur.set8(o + 6, UInt8(e.name.count)); cur.set8(o + 7, e.type.rawValue)
            for (i, c) in e.name.enumerated() { cur.set8(o + 8 + i, c) }
            lastOff = o; o += need
        }
        cur.set16(lastOff + 4, UInt16(Int(cur.u16(lastOff + 4)) + limit - o))
        blocks.append(cur)
        var all = Data()
        for i in blocks.indices {
            if tail {   // a dirent-shaped record: inode 0, rec_len 12, name_len 0, type 0xDE, then the checksum
                blocks[i].set32(bs - 12, 0); blocks[i].set16(bs - 8, 12); blocks[i].set8(bs - 6, 0); blocks[i].set8(bs - 5, 0xDE)
                blocks[i].set32(bs - 4, dirChecksum(n, blocks[i]))
            }
            all += blocks[i]
        }
        try writeDataInternal(n, offset: 0, all, metadata: true)
        let size = UInt64(blocks.count) * bs64
        if try inode(n).size > size { try truncateInternal(n, size) }
        var raw = try rawInode(n)
        raw.set32(0x20, raw.u32(0x20) & ~Self.indexFlag)
        try putInode(n, &raw)
    }

    func addEntry(_ e: DirEntry, to dir: UInt32) throws {
        let l = try dirListing(try inode(dir), raw: try rawInode(dir))
        guard !l.entries.contains(where: { $0.name.elementsEqual(e.name) }) else { throw POSIXError(.EEXIST) }
        try writeDirContent(dir, parent: l.parent, l.entries + [e], tail: l.tail)
        var d = try rawInode(dir); touch(&d); try putInode(dir, &d)
    }

    @discardableResult
    func removeEntry(_ name: [UInt8], from dir: UInt32) throws -> DirEntry {
        let l = try dirListing(try inode(dir), raw: try rawInode(dir))
        guard let i = l.entries.firstIndex(where: { $0.name.elementsEqual(name) }) else { throw POSIXError(.ENOENT) }
        let e = l.entries[i]
        var rest = l.entries; rest.remove(at: i)
        try writeDirContent(dir, parent: l.parent, rest, tail: l.tail)
        var d = try rawInode(dir); touch(&d); try putInode(dir, &d)
        return e
    }

    func unlinkInternal(in dir: UInt32, name: [UInt8], keepInode: Bool) throws -> UInt32 {
        guard let e = try entry(in: dir, name: name) else { throw POSIXError(.ENOENT) }
        guard e.type != .directory else { throw POSIXError(.EISDIR) }
        try removeEntry(name, from: dir)
        var raw = try rawInode(e.inode)
        guard raw.u16(0x1A) > 0 else { throw Ext4Error.corrupt("inode \(e.inode) without links") }
        let links = raw.u16(0x1A) - 1
        raw.set16(0x1A, links); touch(&raw)
        if links == 0 { raw.set32(0x14, now32()) }   // i_dtime
        try putInode(e.inode, &raw)
        if links == 0 && !keepInode { try truncateInternal(e.inode, 0); try freeInode(e.inode) }
        return e.inode
    }

    func removeDirectoryInternal(in dir: UInt32, name: [UInt8]) throws {
        guard let e = try entry(in: dir, name: name) else { throw POSIXError(.ENOENT) }
        guard e.type == .directory else { throw POSIXError(.ENOTDIR) }
        guard try dirListing(try inode(e.inode), raw: try rawInode(e.inode)).entries.isEmpty else { throw POSIXError(.ENOTEMPTY) }
        try removeEntry(name, from: dir)
        var p = try rawInode(dir); p.set16(0x1A, p.u16(0x1A) - 1); try putInode(dir, &p)   // its ".." is gone
        let g = group(ofInode: e.inode); setGd16(g, 0x10, gd16(g, 0x10) - 1)
        var raw = try rawInode(e.inode); raw.set16(0x1A, 0); raw.set32(0x14, now32()); try putInode(e.inode, &raw)
        try truncateInternal(e.inode, 0)   // the "." block
        try freeInode(e.inode)
    }

    // MARK: public namespace operations, one transaction each

    public func entry(in dir: UInt32, name: [UInt8]) throws -> DirEntry? {
        try dirListing(try inode(dir), raw: try rawInode(dir)).entries.first { $0.name.elementsEqual(name) }
    }

    public func createFile(in dir: UInt32, name: [UInt8], perm: UInt16 = 0o644) throws -> UInt32 { try transaction { try create(.regular, perm: perm, in: dir, name: name) } }
    public func makeDirectory(in dir: UInt32, name: [UInt8], perm: UInt16 = 0o755) throws -> UInt32 { try transaction { try create(.directory, perm: perm, in: dir, name: name) } }

    func create(_ type: FileType, perm: UInt16, in dir: UInt32, name: [UInt8]) throws -> UInt32 {
        try Self.checkName(name)
        let n = try newInode(type, perm: perm, group: group(ofInode: dir))
        if type == .directory {
            try writeDirContent(n, parent: dir, [], tail: false)
            var raw = try rawInode(n); raw.set16(0x1A, 2); try putInode(n, &raw)   // "." and the parent's entry
            let g = group(ofInode: n); setGd16(g, 0x10, gd16(g, 0x10) + 1)
            var p = try rawInode(dir); p.set16(0x1A, p.u16(0x1A) + 1); try putInode(dir, &p)   // the new ".."
        }
        try addEntry(DirEntry(inode: n, name: name, type: type), to: dir)
        return n
    }

    public func makeSymlink(in dir: UInt32, name: [UInt8], target: [UInt8]) throws -> UInt32 {
        try transaction { try makeSymlinkBody(in: dir, name: name, target: target) }
    }

    private func makeSymlinkBody(in dir: UInt32, name: [UInt8], target: [UInt8]) throws -> UInt32 {
        try Self.checkName(name)
        guard !target.isEmpty else { throw POSIXError(.EINVAL) }
        let n = try newInode(.symlink, perm: 0o777, group: group(ofInode: dir))
        if target.count < 60 {   // "fast": the target lives in i_block
            var raw = try rawInode(n)
            raw.replaceSubrange(0x28..<0x28 + target.count, with: target)
            setSize(&raw, .symlink, UInt64(target.count))
            try putInode(n, &raw)
        } else {
            var raw = try rawInode(n); initExtentRoot(&raw); try putInode(n, &raw)
            try writeDataInternal(n, offset: 0, Data(target), metadata: false)
        }
        try addEntry(DirEntry(inode: n, name: name, type: .symlink), to: dir)
        return n
    }

    /// Hard link.
    public func link(_ n: UInt32, to dir: UInt32, name: [UInt8]) throws {
        try transaction {
        try Self.checkName(name)
        let ino = try inode(n)
        guard ino.type != .directory else { throw POSIXError(.EPERM) }
        guard ino.links < 65000 else { throw POSIXError(.EMLINK) }
        try addEntry(DirEntry(inode: n, name: name, type: ino.type), to: dir)
        var raw = try rawInode(n); raw.set16(0x1A, raw.u16(0x1A) + 1); touch(&raw); try putInode(n, &raw)
        }
    }

    /// Removes the name. Returns the inode. With `keepInode` the inode (links 0) stays until `release`; otherwise freed now.
    @discardableResult
    public func unlink(in dir: UInt32, name: [UInt8], keepInode: Bool = false) throws -> UInt32 {
        try transaction { try unlinkInternal(in: dir, name: name, keepInode: keepInode) }
    }

    /// Removes an empty directory.
    public func removeDirectory(in dir: UInt32, name: [UInt8]) throws {
        try transaction { try removeDirectoryInternal(in: dir, name: name) }
    }

    /// rename(2): `name` in `from` becomes `newName` in `dest`, replacing a file by a file or an empty directory by an empty directory.
    /// `keepReplaced`: the replaced file's inode stays allocated until `release` (a host that still holds it open frees it on reclaim).
    public func rename(_ name: [UInt8], in from: UInt32, to newName: [UInt8], in dest: UInt32, keepReplaced: Bool = false) throws {
        try transaction { try renameBody(name, in: from, to: newName, in: dest, keepReplaced: keepReplaced) }
    }

    private func renameBody(_ name: [UInt8], in from: UInt32, to newName: [UInt8], in dest: UInt32, keepReplaced: Bool) throws {
        try Self.checkName(newName)
        guard let e = try entry(in: from, name: name) else { throw POSIXError(.ENOENT) }
        if from == dest && name == newName { return }
        if let t = try entry(in: dest, name: newName) {
            if t.inode == e.inode { return }   // two names for one inode: nothing to do
            if e.type == .directory { try removeDirectoryInternal(in: dest, name: newName) } else { _ = try unlinkInternal(in: dest, name: newName, keepInode: keepReplaced) }
        }
        if e.type == .directory, from != dest {   // a directory cannot move into its own subtree
            var cur = dest, hops = 0
            while cur != 2, hops < 4096 {
                if cur == e.inode { throw POSIXError(.EINVAL) }
                cur = try dirListing(try inode(cur), raw: try rawInode(cur)).parent; hops += 1
            }
        }
        if from == dest {
            let l = try dirListing(try inode(from), raw: try rawInode(from))
            guard let i = l.entries.firstIndex(where: { $0.name.elementsEqual(name) }) else { throw POSIXError(.ENOENT) }
            var es = l.entries
            es[i] = DirEntry(inode: e.inode, name: newName, type: e.type)
            try writeDirContent(from, parent: l.parent, es, tail: l.tail)
            var d = try rawInode(from); touch(&d); try putInode(from, &d)
        } else {
            try removeEntry(name, from: from)
            try addEntry(DirEntry(inode: e.inode, name: newName, type: e.type), to: dest)
            if e.type == .directory {   // its ".." now points at dest; link counts follow
                var p = try rawInode(from); p.set16(0x1A, p.u16(0x1A) - 1); try putInode(from, &p)
                var q = try rawInode(dest); q.set16(0x1A, q.u16(0x1A) + 1); try putInode(dest, &q)
                let ml = try dirListing(try inode(e.inode), raw: try rawInode(e.inode))
                try writeDirContent(e.inode, parent: dest, ml.entries, tail: ml.tail)
            }
        }
        var raw = try rawInode(e.inode); touch(&raw); try putInode(e.inode, &raw)
    }
}
