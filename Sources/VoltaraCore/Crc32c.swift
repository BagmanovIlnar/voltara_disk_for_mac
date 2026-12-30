import Foundation

/// CRC32C (Castagnoli) the way Linux and e2fsprogs use it: start at `~0`, no final inversion, chain results directly.
public enum Crc32c {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 == 1 ? (c >> 1) ^ 0x82F63B78 : c >> 1 }
        return c
    }

    /// Extends `crc` with `data`.
    public static func update(_ crc: UInt32, _ data: Data) -> UInt32 {
        var c = crc
        data.withUnsafeBytes { for b in $0 { c = table[Int(c ^ UInt32(b)) & 0xFF] ^ (c >> 8) } }
        return c
    }

    /// Extends `crc` with `n` as a little-endian 32-bit word.
    public static func update(_ crc: UInt32, le32 n: UInt32) -> UInt32 { update(crc, Data([UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 24)])) }

    /// Extends `crc` with `n` as a big-endian 32-bit word (jbd2).
    public static func update(_ crc: UInt32, be32 n: UInt32) -> UInt32 { update(crc, Data([UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])) }

    /// Checksum of `data` on its own.
    public static func checksum(_ data: Data) -> UInt32 { update(~0, data) }
}
