import Foundation

/// Forward error correction for the screen video: XOR parity over interleaved groups of a
/// frame's datagrams. With G parity datagrams, data chunk i belongs to group i % G, so a burst of
/// up to G consecutive lost datagrams costs each group at most one chunk – and one missing chunk
/// per group is rebuilt from the parity. Parity is sent after the frame's data, so a frame that
/// arrives complete is never delayed by it.
///
/// Parity datagram (plain, little endian; sealed like every media datagram):
///   [0]       magic 0xD8 (DD.fecMagic)
///   [1]       session id
///   [2..5]    frame id
///   [6..7]    data chunk count of the frame
///   [8..9]    group index g
///   [10..11]  group count G
///   [12..13]  XOR of the payload lengths of the group's chunks
///   [14...]   XOR of the group's chunk payloads (zero-padded to the longest)
enum FEC {
    static let version = 1
    static let headerSize = 14
    /// A parity datagram is this much larger than the data datagrams it protects.
    static let extraBytes = headerSize - DD.chunkHeaderSize

    /// Parity datagrams for a frame of `count` chunks at `ratio` (0 = none).
    static func groups(count: Int, ratio: Double) -> Int {
        guard ratio > 0, count > 0 else { return 0 }
        return min(count, max(1, Int((Double(count) * ratio).rounded(.up))))
    }

    /// XORs `src` into `dst` (dst must be at least as long).
    @inline(__always)
    static func xor(_ dst: UnsafeMutableRawPointer, _ src: UnsafeRawPointer, _ n: Int) {
        var i = 0
        while i + 8 <= n {
            let v = dst.loadUnaligned(fromByteOffset: i, as: UInt64.self) ^ src.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            dst.storeBytes(of: v, toByteOffset: i, as: UInt64.self)
            i += 8
        }
        while i < n {
            dst.storeBytes(of: dst.load(fromByteOffset: i, as: UInt8.self) ^ src.load(fromByteOffset: i, as: UInt8.self),
                           toByteOffset: i, as: UInt8.self)
            i += 1
        }
    }
}
