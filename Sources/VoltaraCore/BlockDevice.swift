import Foundation

/// Random-access byte source: a disk image, `/dev/rdiskNsM`, or an FSKit `FSBlockDeviceResource`.
public protocol BlockDevice: Sendable {
    /// Reads exactly `length` bytes at `offset`; throws on short reads.
    func read(offset: UInt64, length: Int) throws -> Data
}

/// `pread(2)` on any path. Works for image files and `/dev/rdisk*` (device nodes need sector-aligned reads).
public struct FileBlockDevice: BlockDevice {
    private let fd: Int32

    public init(path: String) throws {
        fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    public func read(offset: UInt64, length: Int) throws -> Data {
        guard let off = Int64(exactly: offset) else { throw POSIXError(.EIO) }
        var data = Data(count: length)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off) }
        guard n == length else { throw POSIXError(.EIO, userInfo: [NSLocalizedDescriptionKey: "short read at \(offset): wanted \(length), got \(n)"]) }
        return data
    }
}

/// Adds alignment on top of a device that only accepts sector-sized reads (FSKit's `FSBlockDeviceResource`, `/dev/rdisk*`).
public struct AlignedBlockDevice: BlockDevice {
    public let base: any BlockDevice
    public let sector: UInt64

    public init(base: any BlockDevice, sector: UInt64) { self.base = base; self.sector = sector }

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
}

extension UInt64 {
    /// Saturating: absurd on-disk values become `.max`, which `FileBlockDevice` rejects instead of trapping.
    func clampedTimes(_ b: UInt64) -> UInt64 { let (v, o) = multipliedReportingOverflow(by: b); return o ? .max : v }
    func clampedPlus(_ b: UInt64) -> UInt64 { let (v, o) = addingReportingOverflow(b); return o ? .max : v }
    func clampedTimes(_ b: UInt32) -> UInt64 { clampedTimes(UInt64(b)) }
    func clampedPlus(_ b: UInt32) -> UInt64 { clampedPlus(UInt64(b)) }
}
