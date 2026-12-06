import Foundation

/// Reassembles frames from UDP chunks. Not thread-safe: use from the receive thread only.
final class FrameAssembler {
    /// A class, so a chunk is stored in place. (As a struct, `pending[id]` handed out a copy whose
    /// `chunks` array was then copied again on every write – O(n²) per frame, ~3 ms for a ProRes
    /// frame of ~300 datagrams.)
    private final class Pending {
        var chunks: [Data?]
        var received = 0
        let firstSeenNs: UInt64
        /// Last chunk arrival. A frame still receiving chunks is not stale, even if it is large and
        /// the link is slow (a keyframe over Wi-Fi can take longer than `staleAfterNs` in total).
        var lastSeenNs: UInt64
        /// FEC parity by group index (FEC.swift): (XOR of payloads, XOR of lengths).
        var parity: [Int: (Data, UInt16)] = [:]
        var groups = 0
        init(count: Int, now: UInt64) {
            chunks = Array(repeating: nil, count: count)
            firstSeenNs = now
            lastSeenNs = now
        }
    }

    /// (frame bytes, a previous frame was lost)
    var onFrame: ((Data, Bool) -> Void)?
    /// An incomplete frame timed out.
    var onLoss: (() -> Void)?

    /// Datagrams rebuilt from FEC parity since the last `takeRecovered()`.
    private(set) var recovered = 0
    func takeRecovered() -> Int { defer { recovered = 0 }; return recovered }

    private var pending: [UInt32: Pending] = [:]
    private var lastCompleted: UInt32?
    /// Gap since the last chunk after which an incomplete frame is given up. A real loss is usually
    /// noticed sooner anyway – when the next frame completes – so this only matters for the last
    /// frame before the screen goes idle, and for links that pause (Wi-Fi airtime stalls: there a
    /// short value turned late frames into losses, and every one cost a keyframe).
    var staleAfterNs: UInt64
    /// Upper bound for a frame that keeps trickling in, so a lost chunk cannot stall forever.
    private let maxAgeNs: UInt64

    init(staleAfterMs: Double = 50, maxAgeMs: Double = 500) {
        staleAfterNs = UInt64(staleAfterMs * 1_000_000)
        maxAgeNs = UInt64(max(maxAgeMs, staleAfterMs) * 1_000_000)
    }

    func reset() {
        pending.removeAll()
        lastCompleted = nil
    }

    @inline(__always) private static func isNewer(_ a: UInt32, than b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }

    func ingest(_ buf: UnsafeRawBufferPointer, now: UInt64) {
        guard buf.count > DD.chunkHeaderSize else { return }
        let frameId = buf.readLE(2, as: UInt32.self)
        let index = Int(buf.readLE(6, as: UInt16.self))
        let count = Int(buf.readLE(8, as: UInt16.self))
        guard count > 0, index < count else { return }
        if let last = lastCompleted, !Self.isNewer(frameId, than: last) { return }  // late / duplicate

        let body = UnsafeRawBufferPointer(rebasing: buf[DD.chunkHeaderSize...])

        // Fast path: single-chunk frame.
        if count == 1 {
            pending[frameId] = nil   // its parity may have come first (reordering): not a loss
            complete(frameId, data: Data(body))
            return
        }

        let entry: Pending
        if let existing = pending[frameId] {
            entry = existing
        } else {
            entry = Pending(count: count, now: now)
            pending[frameId] = entry
        }
        guard entry.chunks.count == count, entry.chunks[index] == nil else { return }
        entry.chunks[index] = Data(body)
        entry.received += 1
        entry.lastSeenNs = now
        if !entry.parity.isEmpty && entry.received < count { repair(entry) }
        finishIfComplete(frameId, entry)
    }

    private func finishIfComplete(_ frameId: UInt32, _ entry: Pending) {
        let count = entry.chunks.count
        guard entry.received == count else { return }
        pending[frameId] = nil
        if count == 1 { complete(frameId, data: entry.chunks[0]!); return }
        var total = 0
        for c in entry.chunks { total += c!.count }
        var frame = Data(capacity: total)
        for c in entry.chunks { frame.append(c!) }
        complete(frameId, data: frame)
    }

    /// A parity datagram (plain, with its 0xD8 magic; layout in FEC.swift).
    func ingestParity(_ buf: UnsafeRawBufferPointer, now: UInt64) {
        guard buf.count > FEC.headerSize else { return }
        let frameId = buf.readLE(2, as: UInt32.self)
        let count = Int(buf.readLE(6, as: UInt16.self))
        let group = Int(buf.readLE(8, as: UInt16.self))
        let groups = Int(buf.readLE(10, as: UInt16.self))
        let lengthXor = buf.readLE(12, as: UInt16.self)
        guard count > 0, groups > 0, groups <= count, group < groups else { return }
        if let last = lastCompleted, !Self.isNewer(frameId, than: last) { return }   // frame already done
        let entry: Pending
        if let existing = pending[frameId] {
            entry = existing
        } else {
            entry = Pending(count: count, now: now)
            pending[frameId] = entry
        }
        guard entry.chunks.count == count, entry.parity[group] == nil,
              entry.groups == 0 || entry.groups == groups else { return }
        entry.groups = groups
        entry.parity[group] = (Data(UnsafeRawBufferPointer(rebasing: buf[FEC.headerSize...])), lengthXor)
        entry.lastSeenNs = now
        if entry.received < count { repair(entry) }
        finishIfComplete(frameId, entry)
    }

    /// Rebuilds every chunk that is the only one missing in a group whose parity has arrived.
    private func repair(_ entry: Pending) {
        let count = entry.chunks.count
        for (group, (parity, lengthXor)) in entry.parity {
            var missing = -1
            var i = group
            var twoMissing = false
            while i < count {
                if entry.chunks[i] == nil {
                    if missing >= 0 { twoMissing = true; break }
                    missing = i
                }
                i += entry.groups
            }
            guard missing >= 0, !twoMissing else { continue }
            var rebuilt = parity
            var length = lengthXor
            i = group
            rebuilt.withUnsafeMutableBytes { dst in
                while i < count {
                    if i != missing, let c = entry.chunks[i] {
                        length ^= UInt16(truncatingIfNeeded: c.count)
                        c.withUnsafeBytes { src in FEC.xor(dst.baseAddress!, src.baseAddress!, min(src.count, dst.count)) }
                    }
                    i += entry.groups
                }
            }
            guard Int(length) <= rebuilt.count, length > 0 else { continue }
            entry.chunks[missing] = rebuilt.prefix(Int(length))
            entry.received += 1
            recovered += 1
        }
    }

    private func complete(_ frameId: UInt32, data: Data) {
        var lost = false
        if let last = lastCompleted, frameId != last &+ 1 { lost = true }
        // Anything older that is still incomplete will never be usable.
        if !pending.isEmpty {
            let older = pending.keys.filter { !Self.isNewer($0, than: frameId) }
            if !older.isEmpty {
                lost = true
                older.forEach { pending[$0] = nil }
            }
        }
        lastCompleted = frameId
        onFrame?(data, lost)
    }

    /// Drops frames whose chunks stopped arriving (e.g. last frame before the screen went idle).
    func expireStale(now: UInt64) {
        guard !pending.isEmpty else { return }
        var expired = false
        for (id, entry) in pending
        where now &- entry.lastSeenNs > staleAfterNs || now &- entry.firstSeenNs > maxAgeNs {
            pending[id] = nil
            expired = true
        }
        if expired { onLoss?() }
    }
}
