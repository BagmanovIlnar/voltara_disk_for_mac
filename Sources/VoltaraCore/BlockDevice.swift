import Foundation

/// Random-access byte source: a disk image, `/dev/rdiskNsM`, or an FSKit `FSBlockDeviceResource`.
public protocol BlockDevice: Sendable {
    /// Reads exactly `length` bytes at `offset`; throws on short reads.
    func read(offset: UInt64, length: Int) throws -> Data
}

/// Also writes: whole blocks at block-aligned offsets (ext4 never writes partial metadata).
public protocol WritableBlockDevice: BlockDevice {
    func write(offset: UInt64, _ data: Data) throws
}

/// `pread(2)`/`pwrite(2)` on any path. Works for image files and `/dev/rdisk*` (device nodes need sector-aligned access).
public struct FileBlockDevice: WritableBlockDevice {
    private let fd: Int32

    /// Read-only unless `writable`; writes on a read-only device throw `EROFS`.
    public init(path: String, writable: Bool = false) throws {
        fd = open(path, writable ? O_RDWR : O_RDONLY)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    public func write(offset: UInt64, _ data: Data) throws {
        guard fcntl(fd, F_GETFL) & O_ACCMODE != O_RDONLY else { throw POSIXError(.EROFS) }
        guard let off = Int64(exactly: offset) else { throw POSIXError(.EIO) }
        let n = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off) }
        guard n == data.count else { throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "short write at \(offset): wanted \(data.count), got \(n)"]) }
    }

    public func read(offset: UInt64, length: Int) throws -> Data {
        guard let off = Int64(exactly: offset) else { throw POSIXError(.EIO) }
        var data = Data(count: length)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off) }
        guard n == length else { throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "short read at \(offset): wanted \(length), got \(n)"]) }
        return data
    }
}

/// Adds alignment on top of a device that only accepts sector-sized access (FSKit's `FSBlockDeviceResource`, `/dev/rdisk*`).
/// Writes must come in whole file-system blocks; unaligned edges are read back and merged into whole sectors.
public struct AlignedBlockDevice: WritableBlockDevice {
    public let base: any BlockDevice
    public let sector: UInt64

    public init(base: any BlockDevice, sector: UInt64) { self.base = base; self.sector = sector }

    public func write(offset: UInt64, _ data: Data) throws {
        guard let writable = base as? any WritableBlockDevice else { throw POSIXError(.EROFS) }
        let start = offset / sector * sector, skip = Int(offset - start)
        let end = offset.clampedPlus(UInt64(data.count)), tail = Int((sector - end % sector) % sector)
        if skip == 0 && tail == 0 { try writable.write(offset: offset, data); return }
        var buf = try base.read(offset: start, length: skip + data.count + tail)
        buf.replaceSubrange(skip..<skip + data.count, with: data)
        try writable.write(offset: start, buf)
    }

    public func read(offset: UInt64, length: Int) throws -> Data {
        let start = offset / sector * sector, skip = Int(offset - start)
        let end = offset.clampedPlus(UInt64(length))
        let padded = try base.read(offset: start, length: skip + length + Int((sector - end % sector) % sector))
        guard padded.count >= skip + length else { throw POSIXError(.EIO) }
        return Data(padded[skip..<skip + length])
    }
}

// Apple platforms are little-endian: raw loads already are LE.
extension Data {
    func u8(_ o: Int) -> UInt8 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt8.self) } }
    func u16(_ o: Int) -> UInt16 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) } }
    func u32(_ o: Int) -> UInt32 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) } }
    func u64(_ o: Int) -> UInt64 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) } }
    /// Big-endian, for the jbd2 journal.
    func be32(_ o: Int) -> UInt32 { u32(o).byteSwapped }

    mutating func set8(_ o: Int, _ v: UInt8) { withUnsafeMutableBytes { $0.storeBytes(of: v, toByteOffset: o, as: type(of: v)) } }
    mutating func set16(_ o: Int, _ v: UInt16) { withUnsafeMutableBytes { $0.storeBytes(of: v, toByteOffset: o, as: type(of: v)) } }
    mutating func set32(_ o: Int, _ v: UInt32) { withUnsafeMutableBytes { $0.storeBytes(of: v, toByteOffset: o, as: type(of: v)) } }
    mutating func set64(_ o: Int, _ v: UInt64) { withUnsafeMutableBytes { $0.storeBytes(of: v, toByteOffset: o, as: type(of: v)) } }
    mutating func setBE32(_ o: Int, _ v: UInt32) { set32(o, v.byteSwapped) }
}

extension UInt64 {
    /// Saturating: absurd on-disk values become `.max`, which `FileBlockDevice` rejects instead of trapping.
    func clampedTimes(_ b: UInt64) -> UInt64 { let (v, o) = multipliedReportingOverflow(by: b); return o ? .max : v }
    func clampedPlus(_ b: UInt64) -> UInt64 { let (v, o) = addingReportingOverflow(b); return o ? .max : v }
    func clampedTimes(_ b: UInt32) -> UInt64 { clampedTimes(UInt64(b)) }
    func clampedPlus(_ b: UInt32) -> UInt64 { clampedPlus(UInt64(b)) }
}
