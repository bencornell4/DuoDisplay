import Foundation

/// Bitrate, pacing and FEC for streams that do not run over Thunderbolt (Wi-Fi, Ethernet).
///
/// Fed once per second with the receiver's report (frames lost after FEC, capture→screen latency,
/// fps, FEC repairs). Pure logic – no clocks, no I/O – so the network lab (NetLab.swift) and the
/// live sender run exactly the same code.
///
/// Rules (AIMD with a delay signal, like WebRTC's GCC in spirit, much simpler):
/// • Baseline latency = lowest average latency of the last `baselineWindow` active reports.
/// • Congested = average latency > baseline + `delayMarginMs`, worst-frame latency > baseline +
///   `spikeMarginMs` for 2 reports in a row, ≥ 3 frames lost after FEC, or (without FEC) any loss.
///   One or two losses with flat latency count as radio loss: FEC gets stronger, the rate stays.
///   Mild → × 0.8, severe (≥ 3 lost or latency > baseline + 3 × margin) → × 0.6, at most once per
///   report and not twice in a row unless severe (the next report still shows the old rate).
/// • Increase only after `goodNeeded` clean reports of an *active* screen (fps ≥ 10: an idle
///   screen proves nothing about capacity): +8 %, but only +3 % while below the rate that last
///   congested ×1.1 (probe carefully where it hurt), never above the ceiling.
/// • Pacing follows the target: `paceFactor` × bitrate, at least `paceMinMbps`, at most the ceiling.
/// • FEC: `fecBase` while clean; repairs or losses raise it a step (up to `fecMax`); 10 clean
///   reports lower it a step again.
struct NetworkAdaptation {
    struct Config {
        var ceilingMbps: Double = 40
        var floorMbps: Double = 3
        var startMbps: Double = 20
        var paceFactor: Double = 3.0
        var paceMinMbps: Double = 30
        var paceCeilingMbps: Double = 200
        var delayMarginMs: Double = 20
        var spikeMarginMs: Double = 90
        var goodNeeded = 3
        var baselineWindow = 30
        var fecBase: Double = 0.10
        var fecStep: Double = 0.10
        var fecMax: Double = 0.30
        /// false = never send parity (receiver without FEC).
        var fecAvailable = true
    }

    struct Report {
        var lostFrames: Int
        var latencyMs: Double?
        var latencyMaxMs: Double?
        var fps: Double
        var fecRecovered: Int = 0
        /// What reached the receiver (video + parity), Mbit/s – during congestion ≈ the link's capacity.
        var receivedMbps: Double? = nil
    }

    enum Decision: Equatable { case hold, increase, decrease, severeDecrease }

    let config: Config
    private(set) var bitrateMbps: Double
    private(set) var fecRatio: Double
    private(set) var lastDecision: Decision = .hold
    private(set) var baselineMs: Double?
    private var recentLatencies: [Double] = []
    private var goodStreak = 0
    private var spikeStreak = 0
    private var decreasedLastReport = false
    private var cleanForFEC = 0
    private var congestedAtMbps: Double?
    private var previousLatencyMs: Double?
    /// Throughput the receiver got while the link was congested (≈ capacity); nil = unknown / stale.
    private(set) var capacityMbps: Double?

    init(config: Config) {
        self.config = config
        bitrateMbps = min(config.ceilingMbps, max(config.floorMbps, config.startMbps))
        fecRatio = config.fecAvailable ? config.fecBase : 0
    }

    var paceMbps: Double {
        let normal = min(config.paceCeilingMbps, max(config.paceMinMbps, bitrateMbps * config.paceFactor))
        // After congestion: do not push faster than the link drained, or a keyframe overflows its
        // queue and is lost again – but always a bit faster than the video itself.
        guard let capacityMbps else { return normal }
        return min(normal, max(capacityMbps * 1.25, bitrateMbps * (1 + fecRatio) * 1.3))
    }

    /// A loss reached the sender as a keyframe request (between the once-a-second reports).
    /// Two within `burstWindowNs` – more than FEC could repair – cut the rate right away (× 0.7, at
    /// most every 500 ms) instead of waiting up to a second for the report. Returns true if it cut.
    @discardableResult
    mutating func noteLoss(now: UInt64) -> Bool {
        let burstWindowNs: UInt64 = 600_000_000
        lossTimes.append(now)
        lossTimes.removeAll { now &- $0 > burstWindowNs }
        guard lossTimes.count >= 2, now &- lastFastCutNs > 500_000_000 else { return false }
        lastFastCutNs = now
        lossTimes.removeAll()
        congestedAtMbps = bitrateMbps
        bitrateMbps = max(config.floorMbps, bitrateMbps * 0.7)
        goodStreak = 0
        decreasedLastReport = true   // the next report still shows the old rate
        lastDecision = .decrease
        if config.fecAvailable { fecRatio = min(config.fecMax, fecRatio + config.fecStep) }
        return true
    }
    private var lossTimes: [UInt64] = []
    private var lastFastCutNs: UInt64 = 0

    /// Returns true if the bitrate changed.
    @discardableResult
    mutating func update(_ r: Report) -> Bool {
        let active = r.fps >= 10
        if active, let l = r.latencyMs {
            recentLatencies.append(l)
            if recentLatencies.count > config.baselineWindow { recentLatencies.removeFirst() }
            baselineMs = recentLatencies.min()
        }
        let base = baselineMs ?? r.latencyMs ?? 0
        let latency = r.latencyMs ?? 0
        // Above the baseline *and still rising*: a queue is building. A latency that is high but flat
        // (e.g. airtime stalls that a lower bitrate cannot fix) waits for the severe threshold.
        let rising = previousLatencyMs.map { latency > $0 + 1 } ?? true
        if active { previousLatencyMs = r.latencyMs }
        let delayHigh = latency > base + config.delayMarginMs && rising
        let severeDelay = (r.latencyMs ?? 0) > base + 3 * config.delayMarginMs
        if (r.latencyMaxMs ?? 0) > base + config.spikeMarginMs { spikeStreak += 1 } else { spikeStreak = 0 }
        let spiking = spikeStreak >= 2
        // A loss or two without rising latency looks like random (radio) loss, which a lower bitrate
        // does not cure – FEC does. Losses with rising latency, or many of them, are congestion.
        let heavyLoss = r.lostFrames >= 3
        let severe = heavyLoss || severeDelay
        let congested = heavyLoss || delayHigh || spiking || (r.lostFrames > 0 && !config.fecAvailable)

        // FEC strength
        if config.fecAvailable {
            if r.lostFrames > 0 || r.fecRecovered > 0 {
                cleanForFEC = 0
                if r.lostFrames > 0 || fecRatio < config.fecBase + config.fecStep {
                    fecRatio = min(config.fecMax, fecRatio + config.fecStep)
                }
            } else {
                cleanForFEC += 1
                if cleanForFEC >= 10 {
                    cleanForFEC = 0
                    fecRatio = max(config.fecBase, fecRatio - config.fecStep)
                }
            }
        }

        let old = bitrateMbps
        if congested {
            goodStreak = 0
            if let rx = r.receivedMbps, rx > 0.5, delayHigh || severe {
                capacityMbps = rx
            }
            if !decreasedLastReport || severe {
                congestedAtMbps = bitrateMbps
                var target = bitrateMbps * (severe ? 0.6 : 0.8)
                // Video + parity must fit into what actually got through.
                if let capacityMbps { target = min(target, 0.85 * capacityMbps / (1 + fecRatio)) }
                bitrateMbps = max(config.floorMbps, target)
                lastDecision = severe ? .severeDecrease : .decrease
                decreasedLastReport = true
            } else {
                lastDecision = .hold
                decreasedLastReport = false
            }
        } else {
            decreasedLastReport = false
            if active { goodStreak += 1 }
            // Long clean stretch: the link may have improved since then – probe normally again.
            if goodStreak >= 15 { congestedAtMbps = nil; capacityMbps = nil }
            // Delivered more than the old estimate without trouble: the estimate was too low.
            if let rx = r.receivedMbps, let c = capacityMbps, rx > c { capacityMbps = rx }
            if goodStreak >= config.goodNeeded && bitrateMbps < config.ceilingMbps {
                // Carefully only close to where it last hurt; faster after a long clean stretch.
                let careful = congestedAtMbps.map { bitrateMbps > $0 * 0.85 && bitrateMbps < $0 * 1.1 } ?? false
                let step = careful ? 1.03 : (goodStreak >= 6 ? 1.20 : 1.10)
                bitrateMbps = min(config.ceilingMbps, bitrateMbps * step + 0.25)
                lastDecision = .increase
            } else {
                lastDecision = .hold
            }
        }
        return abs(bitrateMbps - old) > 0.01
    }
}

/// Keyframe-request storm guard: a keyframe the sender just made is probably still on its way
/// (a 300 KB keyframe paced at 30 Mbit/s takes 80 ms), and the receiver asks again every 100 ms
/// while it waits. Without this, every repeat produced another huge keyframe, which congested
/// the link further and got lost again.
struct KeyframeGuard {
    var minGapNs: UInt64 = 250_000_000
    private var lastForcedNs: UInt64 = 0
    private(set) var suppressed = 0

    /// `inFlightNs`: estimated time the last keyframe needs on the link.
    mutating func allow(now: UInt64, inFlightNs: UInt64) -> Bool {
        let gap = max(minGapNs, 2 * inFlightNs)
        if lastForcedNs != 0 && now &- lastForcedNs < gap {
            suppressed += 1
            return false
        }
        lastForcedNs = now
        return true
    }
}
