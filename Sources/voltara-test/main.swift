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

for (name, test) in tests {
    let before = failures
    do { try test() } catch { failures += 1; print("✘ \(name): threw \(error)") }
    print(failures == before ? "✔ \(name)" : "✘ \(name)")
}
print(failures == 0 ? "all \(tests.count) tests passed" : "\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)

// MARK: - FSKit glue (everything that works without fskitd)

func volumeGlue() throws {
    let volume = try Ext4Volume(fs: try image("ext4.img"))
    eq(volume.name.string, "voltara", "volume name")
    eq(volume.volumeStatistics.totalBlocks, 2048, "statfs blocks")
    eq(volume.volumeStatistics.blockSize, 4096, "statfs block size")
    ok(volume.supportedVolumeCapabilities.supportsSymbolicLinks && volume.supportedVolumeCapabilities.caseFormat == .sensitive, "capabilities")
    eq(volume.maximumNameLength, 255, "pathconf name length")
}
