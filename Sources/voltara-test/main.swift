import Foundation
import FSKit
@testable import VoltaraCore
@testable import VoltaraFS

// Minimal check harness: Command Line Tools ship neither XCTest nor a working swift-testing. `swift run voltara-test` exits 1 on failure.
var failures = 0
func eq<T: Equatable>(_ actual: T, _ expected: T, _ what: String, line: UInt = #line) {
    if actual != expected {
        failures += 1
        print("✘ \(what) [line \(line)]\n    got:      \(String(describing: actual).prefix(300))\n    expected: \(String(describing: expected).prefix(300))")
    }
}
func ok(_ condition: Bool, _ what: String, line: UInt = #line) { if !condition { failures += 1; print("✘ \(what) [line \(line)]") } }
func fails<E: Error & Equatable>(_ expected: E, _ what: String = "", line: UInt = #line, _ body: () throws -> some Any) {
    do { _ = try body(); failures += 1; print("✘ \(what) [line \(line)]: expected \(expected), got nothing") }
    catch { ok(error as? E == expected, "\(what) [line \(line)]: expected \(expected), got \(error)") }
}
func failsAny(_ what: String = "", line: UInt = #line, _ body: () throws -> some Any) {
    do { _ = try body(); failures += 1; print("✘ \(what) [line \(line)]: expected an error") } catch {}
}

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures")
func image(_ name: String) throws -> Ext4 { try Ext4(device: try FileBlockDevice(path: fixtures.appendingPathComponent(name).path)) }
/// `yes 0123456789 | head -c n`, see Fixtures/make.sh
func yesPattern(_ n: Int) -> Data { Data(String(repeating: "0123456789\n", count: n / 11 + 1).utf8).prefix(n) }

let tests: [(String, () throws -> Void)] = [
    ("ext4Image", ext4Image),
    ("ext3Image", ext3Image),
    ("extentTreeWithIndexLevel", extentTreeWithIndexLevel),
    ("syntheticHtreeDirectoryAndHoles", syntheticHtreeDirectoryAndHoles),
    ("garbageAndCorruption", garbageAndCorruption),
    ("alignedDevicePath", alignedDevicePath),
    ("volumeGlue", volumeGlue),
    ("writerExt4", writerExt4),
    ("writerExt3", writerExt3),
    ("journalReplay", journalReplay),
    ("journalCsum3", journalCsum3),
    ("writerIndexedDirectory", writerIndexedDirectory),
    ("writerCrashAfterCommit", writerCrashAfterCommit),
    ("volumeWrite", volumeWrite),
]

// MARK: - real images (mke2fs, see Fixtures/make.sh)

/// ext4: extents, 64bit descriptors, multi-block dir with a deleted entry, fast + slow symlink.
func ext4Image() throws {
    let fs = try image("ext4.img")
    eq(fs.blockSize, 4096, "block size"); eq(fs.inodeSize, 256, "inode size")
    eq(fs.volumeName, "voltara", "volume name"); eq(fs.uuidString, "12345678-1234-1234-1234-123456789abc", "uuid")
    ok(!fs.needsRecovery, "cleanly unmounted")

    eq(Set(try fs.list("/").map(\.nameString)), ["lost+found", "hello.txt", "big.txt", "empty.txt", "dir", "link", "longlink", "many"], "root entries")
    eq(try fs.read("/hello.txt"), Data("Hello from ext4!\n".utf8), "hello.txt")
    eq(try fs.read("/empty.txt"), Data(), "empty.txt")
    eq(try fs.read("/big.txt"), yesPattern(100_000), "big.txt")
    eq(try fs.read("/big.txt", offset: 99_990), yesPattern(100_000).suffix(10), "big.txt tail")
    eq(try fs.read("/dir/nested/deep.bin"), Data(((1...1000).map(String.init).joined(separator: "\n") + "\n").utf8), "nested file")
    eq(String(decoding: try fs.readLink("/link"), as: UTF8.self), "hello.txt", "fast symlink")
    eq(String(decoding: try fs.readLink("/longlink"), as: UTF8.self), String(repeating: "./", count: 25) + "dir/nested/deep.bin", "slow symlink")

    let many = try fs.inode(at: "/many")
    eq(many.size, 4 * 4096, "/many is 4 linear blocks (mke2fs -d never builds htree)")
    let names = Set(try fs.list("/many").map(\.nameString))
    eq(names.count, 999, "/many entries (f0500 unlinked with debugfs)")
    ok(!names.contains("f0500") && names.contains("f0999"), "/many contents")
    eq(try fs.inode(at: "/many/f0001").type, .regular, "/many entry type")

    fails(Ext4Error.notFound("/nope.txt"), "missing file") { try fs.read("/nope.txt") }
    fails(Ext4Error.notDirectory("/hello.txt"), "list a file") { try fs.list("/hello.txt") }
}

/// ext3: block-mapped inodes (single + double indirect), 32-byte descriptors.
func ext3Image() throws {
    let fs = try image("ext3.img")
    eq(fs.blockSize, 1024, "block size"); eq(fs.inodeSize, 128, "inode size")
    eq(try fs.list("/").map(\.nameString).sorted(), ["dir", "hello.txt", "indirect.bin", "lost+found"], "root entries")
    let big = try fs.inode(at: "/indirect.bin")   // 300 KB = 12 direct + 256 single-indirect + rest double-indirect
    ok(!big.usesExtents, "indirect.bin is block-mapped")
    eq(try fs.read("/indirect.bin"), yesPattern(300_000), "double-indirect file")
    eq(try fs.read("/indirect.bin", offset: 269_000, length: 16), yesPattern(300_000)[269_000..<269_016], "double-indirect tail")
    eq(try fs.read("/hello.txt"), Data("ext3\n".utf8), "hello.txt")
}

// MARK: - synthetic images (no e2fsprogs needed)

func extentTreeWithIndexLevel() throws {
    var root = Data(count: 60)
    root.set(0, 0xF30A); root.set(2, 1); root.set(6, 1)   // depth 1, one index entry
    root.set(12, 0); root.set(16, 7)                          // logical 0 → node in block 7
    var leaf = Data(count: 4096)
    leaf.set(0, 0xF30A); leaf.set(2, 2); leaf.set(6, 0)   // depth 0, two extents
    leaf.set(12, 0); leaf.set(16, 10); leaf.set(20, 100)   // 10 blocks at 100
    leaf.set(24, 10); leaf.set(28, 5 | 0x8000); leaf.set(32, 200)   // 5 preallocated (uninitialized) blocks
    let extents = try Ext4.parseExtentTree(root: root) { $0 == 7 ? leaf : Data() }
    eq(extents, [Extent(logical: 0, length: 10, physical: 100, initialized: true),
                 Extent(logical: 10, length: 5, physical: 200, initialized: false)], "extent tree")
}

/// Hand-built htree directory (mke2fs -d never indexes): dx_root, a dx_node, a leaf, and a leaf that
/// starts with a deleted entry. Read linearly with the index skipped. Also: holes and preallocated extents read as zeros.
func syntheticHtreeDirectoryAndHoles() throws {
    let bs = 1024
    var d = superblock()
    d.set(2048 + 8, 3)   // group 0 inode table at block 3
    // inode 2: htree directory spanning blocks 4...7 (bytes 4096...)
    d.replaceSubrange(3072 + 128..<3072 + 256, with: inode(mode: 0x41ED, size: UInt32(4 * bs), flags: 0x8_0000 | 0x1_000, extentRoot: [(0, 4, 4)]))
    // inode 3: regular file: data block, hole, preallocated block
    d.replaceSubrange(3072 + 256..<3072 + 384, with: inode(mode: 0x81A4, size: UInt32(3 * bs), flags: 0x8_0000, extentRoot: [(0, 1, 6), (2, 1 | 0x8000, 6)]))
    var root = Data(count: bs)                                         // dx_root: dot, dotdot spanning the block, then dx_root_info + entries
    dirent(&root, at: 0, inode: 2, name: ".", type: 2, rec: 12)
    dirent(&root, at: 12, inode: 2, name: "..", type: 2, rec: bs - 12)
    root.set(24 + 4, 1); root.set(24 + 5, 8); root.set(24 + 6, 1)
    root.set(32, 0); root.set(36, 5)                            // entry: hash 0 → block 5
    d.replaceSubrange(4096..<5120, with: root)
    var node = Data(count: bs)                                         // dx_node: fake dirent (inode 0) spanning the block, then entries
    node.set(4, UInt16(bs)); node.set(7, 0xDE)
    node.set(8, 0); node.set(12, 6); node.set(16, 0x8000); node.set(20, 7)
    d.replaceSubrange(5120..<6144, with: node)
    var leaf = Data(count: bs)
    dirent(&leaf, at: 0, inode: 4, name: "f1", type: 1, rec: 12)
    dirent(&leaf, at: 12, inode: 5, name: "f2", type: 1, rec: bs - 12)
    d.replaceSubrange(6144..<7168, with: leaf)
    var leaf2 = Data(count: bs)                                        // starts with a deleted entry
    leaf2.set(4, 16)
    dirent(&leaf2, at: 16, inode: 6, name: "f3", type: 1, rec: 12)
    dirent(&leaf2, at: 28, inode: 7, name: "f4", type: 2, rec: bs - 28)
    d.replaceSubrange(7168..<8192, with: leaf2)
    let fs = try Ext4(device: MemoryDevice(data: d))

    eq(try fs.list(try fs.inode(2)), [DirEntry(inode: 4, name: Array("f1".utf8), type: .regular),
                                      DirEntry(inode: 5, name: Array("f2".utf8), type: .regular),
                                      DirEntry(inode: 6, name: Array("f3".utf8), type: .regular),
                                      DirEntry(inode: 7, name: Array("f4".utf8), type: .directory)], "htree dir entries")
    eq(try fs.read(try fs.inode(3)), leaf + Data(count: 2 * bs), "hole + preallocated read as zeros")
}

func garbageAndCorruption() throws {
    failsAny("zeros") { try Ext4(device: MemoryDevice(data: Data(count: 1 << 20))) }
    failsAny("random bytes") { try Ext4(device: MemoryDevice(data: Data((0..<65536).map { _ in UInt8.random(in: .min ... .max) }))) }
    let poisoned: [(String, (inout Data) -> Void)] = [
        ("log block size", { $0.set(1024 + 0x18, 99) }),
        ("inode size", { $0.set(1024 + 0x58, 100) }),
        ("inodes per group", { $0.set(1024 + 0x28, 0) }),
        ("encryption", { $0.set(1024 + 0x60, 0x1_0000) }),
        ("bigalloc", { $0.set(1024 + 0x64, 0x200) }),
        ("desc size", { $0.set(1024 + 0x60, 0x80); $0.set(1024 + 0xFE, 2048) }),
    ]
    for (what, patch) in poisoned { failsAny(what) { try Ext4(device: MemoryDevice(data: superblock(patch))) } }
    // extent index pointing at itself: must give up, not loop forever
    var root = Data(count: 60)
    root.set(0, 0xF30A); root.set(2, 1); root.set(6, 1); root.set(16, 1)
    failsAny("extent loop") { try Ext4.parseExtentTree(root: root) { _ in root + Data(count: 4036) } }
}

struct MemoryDevice: BlockDevice {
    let data: Data
    func read(offset: UInt64, length: Int) throws -> Data {
        guard offset <= UInt64(data.count), UInt64(length) <= UInt64(data.count) - offset else { throw POSIXError(.EIO) }
        return Data(data[Int(offset)..<Int(offset) + length])
    }
}

/// Minimal valid superblock at 1024 (1 KiB blocks, 1 group, no features); `patch` poisons fields.
func superblock(_ patch: (inout Data) -> Void = { _ in }) -> Data {
    var d = Data(count: 8192)
    d.set(1024 + 0x38, 0xEF53)      // magic
    d.set(1024 + 0x60, 0x2)         // incompat: FILETYPE
    d.set(1024 + 0x00, 111)         // inodes_count
    d.set(1024 + 0x04, 8)           // blocks_count
    d.set(1024 + 0x14, 1)           // first_data_block
    d.set(1024 + 0x20, 8192)        // blocks_per_group
    d.set(1024 + 0x28, 111)         // inodes_per_group
    d.set(1024 + 0x3A, 1)           // state: clean
    d.set(1024 + 0x4C, 1)           // rev_level
    d.set(1024 + 0x58, 128)         // inode_size
    patch(&d)
    return d
}

func inode(mode: UInt16, size: UInt32, flags: UInt32, extentRoot: [(logical: UInt32, len: UInt16, phys: UInt32)]) -> Data {
    var d = Data(count: 128)
    d.set(0, mode); d.set(4, size); d.set(0x20, flags)
    var root = Data(count: 60)
    root.set(0, 0xF30A); root.set(2, UInt16(extentRoot.count))
    for (i, e) in extentRoot.enumerated() {
        root.set(12 + 12 * i, e.logical); root.set(16 + 12 * i, e.len); root.set(20 + 12 * i, e.phys)
    }
    d.replaceSubrange(0x28..<0x64, with: root)
    return d
}

func dirent(_ d: inout Data, at o: Int, inode: UInt32, name: String, type: UInt8, rec: Int) {
    d.set(o, inode); d.set(o + 4, UInt16(rec)); d.set(o + 6, UInt8(name.utf8.count)); d.set(o + 7, type)
    d.replaceSubrange((o + 8)..<(o + 8 + name.utf8.count), with: Array(name.utf8))
}

extension Data {
    mutating func set<T: FixedWidthInteger>(_ o: Int, _ v: T) {
        withUnsafeMutableBytes { buf in Swift.withUnsafeBytes(of: v.littleEndian) { buf.baseAddress!.advanced(by: o).copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }
    }
}

// MARK: - FSKit path

/// Stands in for `FSBlockDeviceResource`: crashes on anything but whole-sector reads.
struct StrictDevice: BlockDevice {
    let base: FileBlockDevice, sector: UInt64
    func read(offset: UInt64, length: Int) throws -> Data {
        precondition(offset % sector == 0 && length % Int(sector) == 0, "unaligned read \\(offset)+\(length)")
        return try base.read(offset: offset, length: length)
    }
}

func alignedDevicePath() throws {
    for sector in [UInt64(512), 4096] {
        let base = try FileBlockDevice(path: fixtures.appendingPathComponent("ext4.img").path)
        let fs = try Ext4(device: AlignedBlockDevice(base: StrictDevice(base: base, sector: sector), sector: sector))
        eq(try fs.read("/hello.txt"), Data("Hello from ext4!\n".utf8), "hello via \(sector)-byte sectors")
        eq(try fs.read("/big.txt", offset: 99_990, length: 10), yesPattern(100_000).suffix(10), "tail via \(sector)-byte sectors")
        eq(try fs.list("/many").count, 999, "directory via \(sector)-byte sectors")
        ok(fs.freeBlockCount > 0 && fs.freeBlockCount < fs.blockCount, "free blocks via \(sector)-byte sectors")
        ok(try fs.inode(at: "/hello.txt").created > Date(timeIntervalSince1970: 1_700_000_000), "crtime via \(sector)-byte sectors")
        eq(try fs.inode(at: "/hello.txt").allocatedBytes, 4096, "allocated bytes via \(sector)-byte sectors")
    eq(try fs.parent(of: fs.inode(at: "/dir/nested")), try fs.inode(at: "/dir").id, "parent of /dir/nested")
    eq(try fs.parent(of: fs.inode(at: "/dir")), try fs.inode(2).id, "parent of /dir")
    eq(try fs.parent(of: fs.inode(2)), try fs.inode(2).id, "parent of root")
    }
}

// MARK: - run


// MARK: - FSKit glue (everything that works without fskitd)

func volumeGlue() throws {
    let volume = try Ext4Volume(device: try FileBlockDevice(path: fixtures.appendingPathComponent("ext4.img").path), writable: false)
    ok(volume.writer == nil, "read-only resource → read-only volume")
    let rw = try Ext4Volume(device: try FileBlockDevice(path: try tmpCopy("ext4.img"), writable: true), writable: true)
    ok(rw.writer != nil, "writable resource → writer")

    eq(volume.name.string, "voltara", "volume name")
    eq(volume.volumeStatistics.totalBlocks, 2048, "statfs blocks")
    eq(volume.volumeStatistics.blockSize, 4096, "statfs block size")
    ok(volume.supportedVolumeCapabilities.supportsSymbolicLinks && volume.supportedVolumeCapabilities.caseFormat == .sensitive, "capabilities")
    eq(volume.maximumNameLength, 255, "pathconf name length")
}

// MARK: - writer (e2fsck is the oracle: a clean file system exits 0 with nothing to fix)

let e2fsck = "/opt/homebrew/opt/e2fsprogs/sbin/e2fsck"
let bs4: UInt64 = 4096

func tmpCopy(_ name: String) throws -> String {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voltara-test")
    try FileManager.default.createDirectory(atPath: dir.path, withIntermediateDirectories: true)
    let dst = dir.appendingPathComponent(UUID().uuidString + "-" + name).path
    try FileManager.default.copyItem(atPath: fixtures.appendingPathComponent(name).path, toPath: dst)
    return dst
}

func run(_ tool: String, _ args: [String]) -> (code: Int, out: String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    do { try p.run() } catch { return (-1, "cannot run \(tool)") }
    let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (Int(p.terminationStatus), String(decoding: data, as: UTF8.self))
}

func fsckClean(_ image: String, _ what: String, line: UInt = #line) {
    guard FileManager.default.fileExists(atPath: e2fsck) else { print("  (e2fsck missing, skipped)"); return }
    let (code, out) = run(e2fsck, ["-fn", image])
    ok(code == 0 && !out.contains("Fix?") && !out.contains("checksum"), "\(what): e2fsck exit \(code)\n\(out.prefix(1200))", line: line)
}

func utf8(_ s: String) -> [UInt8] { Array(s.utf8) }

/// ext4: create, write (contiguous, overwrite, hole), truncate, mkdir, symlinks, rename, hard link, unlink.
func writerExt4() throws {
    let path = try tmpCopy("ext4.img")
    let dev = try FileBlockDevice(path: path, writable: true)
    let w = try Ext4Writer(device: dev)
    let dir = try w.fs.inode(at: "/dir").id
    let before = w.freeBlocks
    let n = try w.createFile(in: 2, name: utf8("new.txt"))
    try w.write(n, offset: 0, yesPattern(10_000))
    try w.write(n, offset: 9_990, Data("!!!".utf8))
    try w.write(n, offset: 100_000, Data("tail".utf8))
    eq(w.freeBlocks, before - 4, "four blocks allocated (3, then one past a hole)")
    let m = try w.makeDirectory(in: dir, name: utf8("sub"))
    _ = try w.makeSymlink(in: m, name: utf8("l"), target: utf8("hello.txt"))
    _ = try w.makeSymlink(in: m, name: utf8("long"), target: utf8(String(repeating: "ab/", count: 20)))
    let big = try w.createFile(in: 2, name: utf8("big2.bin"), perm: 0o600)
    try w.write(big, offset: 0, Data(count: 3_000_000))
    eq(try w.inode(big).blocks512, 733 * 8, "i_blocks: 733 data blocks, one extent in the inode")
    try w.truncate(big, to: 5000)
    try w.rename(utf8("new.txt"), in: 2, to: utf8("renamed.txt"), in: dir)
    try w.rename(utf8("sub"), in: dir, to: utf8("sub2"), in: 2)
    let hard = try w.entry(in: 2, name: utf8("big2.bin"))!
    try w.link(hard.inode, to: m, name: utf8("hard"))
    eq(try w.inode(hard.inode).links, 2, "hard link count")
    try w.unlink(in: 2, name: utf8("big2.bin"))
    eq(try w.inode(hard.inode).links, 1, "link count after unlink")
    let freeBefore = w.freeInodes
    try w.unlink(in: 2, name: utf8("empty.txt"))
    eq(w.freeInodes, freeBefore + 1, "unlinked inode freed")
    fails(POSIXError(.ENOENT), "rename a missing name") { try w.rename(utf8("nope"), in: 2, to: utf8("x"), in: 2) }
    fails(POSIXError(.ENOTEMPTY), "rmdir a non-empty directory") { try w.removeDirectory(in: 2, name: utf8("sub2")) }
    fails(POSIXError(.EEXIST), "create twice") { try w.createFile(in: 2, name: utf8("hello.txt")) }
    try w.close()

    let fs = try Ext4(device: try FileBlockDevice(path: path))
    ok(!fs.needsRecovery, "cleanly unmounted")
    var tail = Data(yesPattern(10_000)[9_990...]); tail.replaceSubrange(0..<3, with: Data("!!!".utf8))
    eq(try fs.read("/dir/renamed.txt", offset: 9_990, length: 10), tail, "overwritten range")
    eq(try fs.read("/dir/renamed.txt", offset: 100_000), Data("tail".utf8), "sparse tail")
    eq(try fs.read("/dir/renamed.txt", offset: 20_000, length: 10), Data(count: 10), "hole reads as zeros")
    eq(try fs.read("/sub2/hard").count, 5000, "truncated file via its hard link")
    eq(String(decoding: try fs.readLink("/sub2/l"), as: UTF8.self), "hello.txt", "fast symlink")
    eq(String(decoding: try fs.readLink("/sub2/long"), as: UTF8.self), String(repeating: "ab/", count: 20), "slow symlink")
    fails(Ext4Error.notFound("/empty.txt"), "unlinked file is gone") { try fs.read("/empty.txt") }
    fsckClean(path, "writerExt4")
}

/// ext3 (block-mapped): singly and doubly indirect blocks, truncate frees them, rename across directories.
func writerExt3() throws {
    let path = try tmpCopy("ext3.img")
    let w = try Ext4Writer(device: try FileBlockDevice(path: path, writable: true))
    let dir = try w.fs.inode(at: "/dir").id
    let n = try w.createFile(in: dir, name: utf8("new.bin"))
    try w.write(n, offset: 0, Data(count: 300_000))
    try w.write(n, offset: 299_990, Data(repeating: 7, count: 10))
    eq(try w.inode(n).blocks512, (293 + 3) * 2, "293 data blocks + 3 indirect blocks in i_blocks")
    try w.truncate(n, to: 1500)
    eq(try w.inode(n).blocks512, 4, "two direct blocks left")
    let s = try w.makeDirectory(in: dir, name: utf8("s"))
    try w.rename(utf8("new.bin"), in: dir, to: utf8("moved.bin"), in: s)
    try w.close()
    let fs = try Ext4(device: try FileBlockDevice(path: path))
    eq(try fs.read("/dir/s/moved.bin").count, 1500, "ext3 truncated size")
    eq(try fs.read("/dir/s/moved.bin", offset: 1000), Data(count: 500), "truncated content")
    fsckClean(path, "writerExt3")
}

/// A transaction left by a crash (legacy journal format) is replayed at open.
func journalReplay() throws {
    let path = try tmpCopy("ext4.img")
    let dev = try FileBlockDevice(path: path, writable: true)
    let fs = try Ext4(device: dev)
    let j0 = try fs.extents(try fs.inode(8))[0].physical
    var sb = try dev.read(offset: 1024, length: 1024)
    sb.replaceSubrange(0x78..<0x80, with: utf8("replayed"))
    sb.set32(0x3FC, 0); sb.set32(0x3FC, Crc32c.checksum(Data(sb.prefix(0x3FC))))
    var block0 = try dev.read(offset: 0, length: Int(bs4)); block0.replaceSubrange(1024..<2048, with: sb)
    var desc = Data(count: Int(bs4)); desc.setBE32(0, 0xC03B_3998); desc.setBE32(4, 1); desc.setBE32(8, 1)
    desc.setBE32(12, 0); desc.setBE32(16, 8); desc.replaceSubrange(20..<36, with: sb[0x68..<0x78])
    var commit = Data(count: Int(bs4)); commit.setBE32(0, 0xC03B_3998); commit.setBE32(4, 2); commit.setBE32(8, 1)
    var jsb = try dev.read(offset: j0 * bs4, length: Int(bs4)); jsb.setBE32(0x1C, 1)
    try dev.write(offset: j0 * bs4, jsb)
    try dev.write(offset: (j0 + 1) * bs4, desc); try dev.write(offset: (j0 + 2) * bs4, block0); try dev.write(offset: (j0 + 3) * bs4, commit)
    let w = try Ext4Writer(device: dev)
    eq(w.recoveredTransactions, 1, "one transaction replayed")
    eq(try w.fs.inode(2).type, .directory, "root still readable")
    try w.close()
    eq(try Ext4(device: dev).volumeName, "replayed", "replayed superblock")
    fsckClean(path, "journalReplay")
}

/// Our checksum-v3 transaction format is replayed by e2fsck's own recovery.
func journalCsum3() throws {
    guard FileManager.default.fileExists(atPath: e2fsck) else { return }
    let path = try tmpCopy("ext4.img")
    let dev = try FileBlockDevice(path: path, writable: true)
    let fs = try Ext4(device: dev)
    let j0 = try fs.extents(try fs.inode(8))[0].physical
    var jsb = try dev.read(offset: j0 * bs4, length: Int(bs4))   // 64-bit + checksum v3, as modern Linux makes journals
    jsb.setBE32(0x28, 0x12); jsb.set8(0x50, 4); jsb.setBE32(0xFC, 0); jsb.setBE32(0xFC, Ext4Journal.sbChecksum(jsb))
    try dev.write(offset: j0 * bs4, jsb)
    let w = try Ext4Writer(device: dev)
    guard var j = w.journal else { ok(false, "journal opened"); return }
    var sb = try dev.read(offset: 1024, length: 1024)
    sb.replaceSubrange(0x78..<0x80, with: utf8("csum3!\0\0"))
    sb.set32(0x3FC, 0); sb.set32(0x3FC, Crc32c.checksum(Data(sb.prefix(0x3FC))))
    var block0 = try dev.read(offset: 0, length: Int(bs4)); block0.replaceSubrange(1024..<2048, with: sb)
    let entries = try j.writeTransaction([(0, block0)])   // written, not checkpointed: as after a crash
    eq(entries.count, 1, "one journaled block")
    let (code, out) = run(e2fsck, ["-fy", path])
    ok(out.contains("recovering journal") && !out.contains("checksum") && !out.contains("rror"), "e2fsck replays our csum3 transaction (exit \(code))\n\(out.prefix(1200))")
    eq(try Ext4(device: dev).volumeName, "csum3!", "replayed volume name")
}


// MARK: - bisect helper (temporary): VOLTARA_BISECT=1 runs each writer operation alone against e2fsck
func bisect() {
    let steps: [(String, (Ext4Writer, UInt32) throws -> Void)] = [
        ("createFile", { w, _ in _ = try w.createFile(in: 2, name: utf8("a.txt")) }),
        ("write", { w, _ in let n = try w.createFile(in: 2, name: utf8("a.txt")); try w.write(n, offset: 0, Data(count: 10_000)) }),
        ("mkdir", { w, dir in _ = try w.makeDirectory(in: dir, name: utf8("s")) }),
        ("symlink", { w, dir in _ = try w.makeSymlink(in: dir, name: utf8("s"), target: utf8("hello.txt")) }),
        ("longsymlink", { w, dir in _ = try w.makeSymlink(in: dir, name: utf8("s"), target: utf8(String(repeating: "ab/", count: 20))) }),
        ("rename", { w, dir in try w.rename(utf8("hello.txt"), in: 2, to: utf8("h2.txt"), in: dir) }),
        ("link", { w, dir in let e = try w.entry(in: 2, name: utf8("hello.txt"))!; try w.link(e.inode, to: dir, name: utf8("h2.txt")) }),
        ("unlink", { w, _ in try w.unlink(in: 2, name: utf8("empty.txt")) }),
        ("unlink+keep", { w, _ in let n = try w.unlink(in: 2, name: utf8("empty.txt"), keepInode: true); try w.release(n) }),
        ("truncate", { w, _ in let e = try w.entry(in: 2, name: utf8("big.txt"))!; try w.truncate(e.inode, to: 5000) }),
        ("many-create", { w, _ in for i in 0..<300 { _ = try w.createFile(in: 2, name: utf8("f\(i)")) } }),
        ("many-create+rm", { w, _ in for i in 0..<300 { _ = try w.createFile(in: 2, name: utf8("f\(i)")) }; for i in 0..<300 { try w.unlink(in: 2, name: utf8("f\(i)")) } }),
        ("rmdir", { w, dir in _ = try w.makeDirectory(in: dir, name: utf8("s")); try w.removeDirectory(in: dir, name: utf8("s")) }),
        ("rename-dir", { w, dir in try w.rename(utf8("nested"), in: dir, to: utf8("n2"), in: 2); try w.rename(utf8("n2"), in: 2, to: utf8("nested"), in: dir) }),
        ("setmode", { w, _ in let e = try w.entry(in: 2, name: utf8("hello.txt"))!; try w.setMode(e.inode, 0o600); try w.setTimes(e.inode, access: Date(), modification: Date()) }),
        ("write-many", { w, _ in let n = try w.createFile(in: 2, name: utf8("a.txt")); try w.write(n, offset: 0, Data(count: 300_000)) }),
    ]
    for (name, step) in steps {
        let dst = "/tmp/bisect-\(name).img"
        try? FileManager.default.removeItem(atPath: dst)
        try! FileManager.default.copyItem(atPath: fixtures.appendingPathComponent("ext4.img").path, toPath: dst)
        let w = try! Ext4Writer(device: try! FileBlockDevice(path: dst, writable: true))
        let dir = try! w.fs.inode(at: "/dir").id
        do { try step(w, dir); try w.close() } catch { print("FAIL \(name): threw \(error)"); continue }
        let (code, out) = run(e2fsck, ["-fn", dst])
        let problems = out.split(separator: "\n").filter { !$0.hasPrefix("Pass") && !$0.hasPrefix("e2fsck") && !$0.hasPrefix("voltara") && !$0.isEmpty }
        print("\(code == 0 ? "ok  " : "FAIL") \(name)\(problems.isEmpty ? "" : "\n      " + problems.prefix(8).joined(separator: "\n      "))")
    }
    exit(0)
}
if ProcessInfo.processInfo.environment["VOLTARA_BISECT"] != nil { bisect() }


/// An htree directory as Linux builds it (e2fsck -D indexes /many): we rewrite it linearly and e2fsck stays happy.
func writerIndexedDirectory() throws {
    guard FileManager.default.fileExists(atPath: e2fsck) else { return }
    let path = try tmpCopy("ext4.img")
    let (code, out) = run(e2fsck, ["-fDy", path])
    ok(code <= 1 && out.contains("Optimizing"), "e2fsck indexed the directories: \(out.suffix(300))")
    let probe = try Ext4(device: try FileBlockDevice(path: path))
    ok(try probe.inode(at: "/many").isIndexedDir, "/many is an htree now")
    eq(try probe.list("/many").count, 999, "reader lists the indexed directory")
    let w = try Ext4Writer(device: try FileBlockDevice(path: path, writable: true))
    let many = try w.fs.inode(at: "/many").id
    let n = try w.createFile(in: many, name: utf8("new.txt"))
    try w.write(n, offset: 0, Data("after indexing".utf8))
    try w.unlink(in: many, name: utf8("f0001"))
    try w.close()
    let fs = try Ext4(device: try FileBlockDevice(path: path))
    ok(!(try fs.inode(at: "/many").isIndexedDir), "index dropped on rewrite")
    eq(try fs.list("/many").count, 999, "999 entries after +1/-1")
    eq(try fs.read("/many/new.txt"), Data("after indexing".utf8), "file in the rewritten directory")
    fsckClean(path, "writerIndexedDirectory")
}

/// Crash between the commit block and the checkpoint: the next open replays the committed operation.
func writerCrashAfterCommit() throws {
    let path = try tmpCopy("ext4.img")
    let crashed = try Ext4Writer(device: try FileBlockDevice(path: path, writable: true))
    let dir = try crashed.fs.inode(at: "/dir").id
    let n = try crashed.createFile(in: dir, name: utf8("survives.txt"))
    try crashed.write(n, offset: 0, Data("committed".utf8))
    let freeInodes = crashed.freeInodes
    fails(POSIXError(.EEXIST), "name taken") { try crashed.createFile(in: dir, name: utf8("survives.txt")) }
    eq(crashed.freeInodes, freeInodes, "failed operation rolled back in memory")
    crashed.crashAfterCommit = true
    failsAny("simulated crash") { try crashed.write(n, offset: 4096, Data("lost?".utf8)) }
    let w = try Ext4Writer(device: try FileBlockDevice(path: path, writable: true))
    eq(w.recoveredTransactions, 1, "the committed transaction is replayed")
    eq(try w.fs.read("/dir/survives.txt", offset: 4096), Data("lost?".utf8), "committed data survived the crash")
    eq(try w.fs.read("/dir/survives.txt", offset: 9, length: 4087).count, 4087, "hole between the writes")
    try w.close()
    fsckClean(path, "writerCrashAfterCommit")
}

/// The FSKit glue without the kernel: create → write → stat → rename → remove → reclaim → unmount on a copy, then e2fsck.
func volumeWrite() throws {
    let path = try tmpCopy("ext4.img")
    let volume = try Ext4Volume(device: try FileBlockDevice(path: path, writable: true), writable: true)
    var root: FSItem!, dir: FSItem!, file: FSItem!
    volume.activate(options: kernelObject(FSTaskOptions.self)) { r, e in root = r; ok(e == nil, "activate: \(String(describing: e))") }
    volume.lookupItem(named: FSFileName(string: "dir"), inDirectory: root) { f, n, e in dir = f; ok(e == nil && n?.string == "dir", "lookup dir: \(String(describing: e))") }
    // The kernel normally builds request/option objects and their `init()` is unavailable to modules: allocate through the runtime instead.
    func kernelObject<T: NSObject>(_ type: T.Type) -> T { class_createInstance(type, 0) as! T }
    volume.createItem(named: FSFileName(string: "glue.txt"), type: .file, inDirectory: dir, attributes: kernelObject(FSItem.SetAttributesRequest.self)) { f, n, e in
        file = f; ok(e == nil && n?.string == "glue.txt" && f?.inode.size == 0, "createItem: \(String(describing: e))")
    }
    volume.write(contents: Data(repeating: 0x5A, count: 10_000), to: file, at: 0) { n, e in eq(n, 10_000, "write count"); ok(e == nil, "write: \(String(describing: e))") }
    volume.getAttributes(kernelObject(FSItem.GetAttributesRequest.self), of: file) { a, _ in eq(a?.size, 10_000, "size after write via a stale item handle") }
    volume.lookupItem(named: FSFileName(string: "glue.txt"), inDirectory: dir) { f, _, e in eq(f?.inode.size, 10_000, "size after write via lookup"); _ = e }
    // A request the kernel built marks the wanted fields valid; an empty one is a no-op.
    volume.setAttributes(kernelObject(FSItem.SetAttributesRequest.self), on: file) { a, e in ok(e == nil, "setAttributes no-op: \(String(describing: e))"); eq(a?.size, 10_000, "untouched size") }
    volume.renameItem(file, inDirectory: dir, named: FSFileName(string: "glue.txt"), to: FSFileName(string: "renamed.txt"), inDirectory: root, overItem: nil) { n, e in ok(e == nil && n?.string == "renamed.txt", "rename: \(String(describing: e))") }
    volume.removeItem(file, named: FSFileName(string: "renamed.txt"), fromDirectory: root) { e in ok(e == nil, "removeItem: \(String(describing: e))") }
    volume.reclaimItem(file) { e in ok(e == nil, "reclaim: \(String(describing: e))") }
    volume.unmount {}
    let fs = try Ext4(device: try FileBlockDevice(path: path))
    ok(!fs.needsRecovery, "unmount left the volume clean")
    fails(Ext4Error.notFound("/renamed.txt"), "removed file is gone") { try fs.read("/renamed.txt") }
    eq(fs.freeInodeCount, try Ext4(device: try FileBlockDevice(path: fixtures.appendingPathComponent("ext4.img").path)).freeInodeCount, "inode freed on reclaim")
    fsckClean(path, "volumeWrite")
}

for (name, test) in tests {
    let before = failures
    do { try test() } catch { failures += 1; print("✘ \(name): threw \(error)") }
    print(failures == before ? "✔ \(name)" : "✘ \(name)")
}
print(failures == 0 ? "all \(tests.count) tests passed" : "\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
