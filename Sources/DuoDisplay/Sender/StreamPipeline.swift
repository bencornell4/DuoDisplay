import Foundation
import CoreMedia
import Network
import os

/// Capture → encode → UDP. Everything that touches the encoder runs on the capture queue.
final class StreamPipeline {
    struct Stats {
        var frames = 0
        var keyframes = 0
        var bytes = 0
        var packets = 0
        var encodeNsSum: UInt64 = 0
        /// Capture timestamp → frame sent (ScreenCaptureKit + waiting for the encoder + encoding + sending).
        var pipelineNsSum: UInt64 = 0
        /// Capture timestamp → frame handed to us by ScreenCaptureKit (high = WindowServer/GPU busy).
        var captureDelayNsSum: UInt64 = 0
        var captured = 0
        var skipped = 0   // captured frames replaced by a newer one while the encoder was busy
        var keyframesSuppressed = 0   // keyframe requests ignored: one is still on its way (KeyframeGuard)
        var encoderDropped = 0        // frames the encoder took but returned nothing for (rate limits)
    }

    let width: Int
    let height: Int
    let fps: Int
    var lowLatencyEncoder: Bool { encoder.lowLatencyMode }
    var hardwareEncoder: Bool { encoder.hardware }
    var encoderTelemetry: String { encoder.telemetry }
    /// Adaptive bitrate / pacing / FEC (nil: fixed settings – Thunderbolt, or the legacy network mode).
    var adaptive: Bool { adaptation.withLock { $0 } != nil }
    /// Current target bitrate, pacing and FEC ratio.
    var tuning: (bitrateMbps: Double, paceMbps: Double, fecRatio: Double) {
        (encoderBitrate.withLock { $0 }, sender.paceBytesPerSecond * 8 / 1_000_000, sender.fecRatio)
    }
    var paritySent: Int { sender.paritySent }
    var onError: ((Error) -> Void)?

    private let capturer = ScreenCapturer()
    private let encoder: VideoEncoder
    private let sender: UDPVideoSender
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastFrameNs: UInt64 = 0
    // "Latest frame wins": at most one frame in the encoder, at most one waiting (capture queue only).
    private var encoderBusy = false
    private var waiting: (CVPixelBuffer, UInt64)?
    private let stats = OSAllocatedUnfairLock(initialState: Stats())
    private let adaptation = OSAllocatedUnfairLock<NetworkAdaptation?>(initialState: nil)
    private let encoderBitrate = OSAllocatedUnfairLock(initialState: 0.0)
    private var keyframeGuard: KeyframeGuard?        // capture queue only
    private let lastKeyframeBytes = OSAllocatedUnfairLock(initialState: 0)
    /// Adaptive mode only: frames are sent here so pacing never blocks the encoder.
    private var sendQueue: DispatchQueue?
    private let sendState = OSAllocatedUnfairLock(initialState: (inFlight: 0, holdingEncoder: false))

    init(codec: VideoCodec, width: Int, height: Int, fps: Int, bitrateMbps: Double,
         host: NWEndpoint.Host, port: UInt16, session: UInt8, datagramSize: Int, interface: NWInterface?,
         sealer: MediaSealer, paceMbps: Double = 0, lowLatencyRateControl: Bool? = nil,
         adaptation adaptationConfig: NetworkAdaptation.Config? = nil) throws {
        self.width = width
        self.height = height
        self.fps = fps
        var bitrateMbps = bitrateMbps
        var paceMbps = paceMbps
        var fecRatio = 0.0
        if let adaptationConfig {
            let controller = NetworkAdaptation(config: adaptationConfig)
            bitrateMbps = controller.bitrateMbps
            paceMbps = controller.paceMbps
            fecRatio = controller.fecRatio
            adaptation.withLock { $0 = controller }
            keyframeGuard = KeyframeGuard()
            sendQueue = DispatchQueue(label: "duodisplay.send", qos: .userInteractive)
        }
        encoderBitrate.withLock { $0 = bitrateMbps }
        if let lowLatencyRateControl {
            encoder = try VideoEncoder(codec: codec, width: width, height: height, fps: fps, bitrateMbps: bitrateMbps,
                                       lowLatencyRateControl: lowLatencyRateControl)
        } else {
            encoder = try VideoEncoder(codec: codec, width: width, height: height, fps: fps, bitrateMbps: bitrateMbps)
        }
        sender = UDPVideoSender(host: host, port: port, session: session, datagramSize: datagramSize, interface: interface,
                                sealer: sealer)
        sender.paceBytesPerSecond = max(0, paceMbps) * 1_000_000 / 8
        sender.fecRatio = fecRatio
    }

    /// Any thread: the receiver's once-a-second report. Adaptive pipelines retune bitrate, pacing
    /// and FEC; returns the controller's decision (nil = not adaptive).
    @discardableResult
    func handleReceiverReport(_ report: NetworkAdaptation.Report) -> NetworkAdaptation.Decision? {
        guard let (changed, decision, bitrate, pace, fec) = adaptation.withLock({ a -> (Bool, NetworkAdaptation.Decision, Double, Double, Double)? in
            guard a != nil else { return nil }
            let changed = a!.update(report)
            return (changed, a!.lastDecision, a!.bitrateMbps, a!.paceMbps, a!.fecRatio)
        }) else { return nil }
        sender.paceBytesPerSecond = pace * 1_000_000 / 8
        sender.fecRatio = fec
        if changed {
            encoderBitrate.withLock { $0 = bitrate }
            capturer.queue.async { [encoder] in encoder.setBitrate(bitrate) }
        }
        return decision
    }

    func start(displayID: CGDirectDisplayID, showsCursor: Bool) async throws {
        wireEncoder()
        capturer.onFrame = { [weak self] pixelBuffer, pts in
            guard let self else { return }
            let now = hostTimeNs()
            let captureNs = min(hostTimeNs(of: pts), now)
            self.lastPixelBuffer = pixelBuffer
            self.lastFrameNs = now
            self.stats.withLock {
                $0.captured += 1
                $0.captureDelayNsSum += min(now &- captureNs, 2_000_000_000)
            }
            self.submit(pixelBuffer, captureNs: captureNs)
        }
        capturer.onError = { [weak self] error in self?.onError?(error) }
        try await capturer.start(displayID: displayID, width: width, height: height, fps: fps, showsCursor: showsCursor)
    }

    private func wireEncoder() {
        encoder.onEncoded = { [weak self] payload, keyframe, encodeNs, captureNs in
            guard let self else { return }
            guard let sendQueue = self.sendQueue else {
                // Thunderbolt and the fixed network mode: send right here on the encoder's thread.
                self.transmit(payload, keyframe: keyframe, encodeNs: encodeNs, captureNs: captureNs)
                return
            }
            // Adaptive (paced) mode: pacing sleeps must not hold up the encoder – send on our own queue.
            self.sendState.withLock { $0.inFlight += 1 }
            sendQueue.async {
                self.transmit(payload, keyframe: keyframe, encodeNs: encodeNs, captureNs: captureNs)
                let release = self.sendState.withLock { s -> Bool in
                    s.inFlight -= 1
                    guard s.holdingEncoder, s.inFlight < 2 else { return false }
                    s.holdingEncoder = false
                    return true
                }
                if release { self.capturer.queue.async { self.releaseEncoder() } }
            }
        }
        encoder.onFrameDone = { [weak self] in
            guard let self else { return }
            // Back-pressure: with a frame still being paced out besides this one, the next capture
            // waits ("latest frame wins") instead of piling up behind the link.
            let hold = self.sendQueue != nil && self.sendState.withLock { s -> Bool in
                guard s.inFlight >= 2 else { return false }
                s.holdingEncoder = true
                return true
            }
            if !hold { self.capturer.queue.async { self.releaseEncoder() } }
        }
    }

    private func transmit(_ payload: Data, keyframe: Bool, encodeNs: UInt64, captureNs: UInt64) {
        let packets = sender.send(payload, keyframe: keyframe)
        if keyframe { lastKeyframeBytes.withLock { $0 = payload.count } }
        let pipelineNs = hostTimeNs() &- captureNs
        stats.withLock {
            $0.frames += 1
            if keyframe { $0.keyframes += 1 }
            $0.bytes += payload.count
            $0.packets += packets
            $0.encodeNsSum += encodeNs
            if pipelineNs < 2_000_000_000 { $0.pipelineNsSum += pipelineNs }
        }
    }

    /// Capture queue.
    private func releaseEncoder() {
        encoderBusy = false
        if let (pb, captureNs) = waiting {
            waiting = nil
            submit(pb, captureNs: captureNs)
        }
    }

    /// Network lab (NetLab.swift): the same pipeline fed with synthetic frames instead of
    /// ScreenCaptureKit. Call once, then `feed` on `captureQueue`.
    func startWithoutCapture() {
        wireEncoder()
    }
    var captureQueue: DispatchQueue { capturer.queue }
    /// Capture queue only.
    func feed(_ pixelBuffer: CVPixelBuffer, captureNs: UInt64) {
        lastPixelBuffer = pixelBuffer
        lastFrameNs = hostTimeNs()
        stats.withLock { $0.captured += 1 }
        submit(pixelBuffer, captureNs: captureNs)
    }

    /// Capture queue. Never queues more than one frame behind the encoder: a frame that would
    /// have to wait is replaced by the next captured one, so latency cannot build up.
    private func submit(_ pixelBuffer: CVPixelBuffer, captureNs: UInt64) {
        if encoderBusy {
            if waiting != nil { stats.withLock { $0.skipped += 1 } }
            waiting = (pixelBuffer, captureNs)
            return
        }
        encoderBusy = encoder.encode(pixelBuffer, captureNs: captureNs)
    }

    /// Thread-safe. Forces the next frame to be a keyframe; if the screen is idle,
    /// re-encodes the last captured image right away so the receiver recovers immediately.
    func requestKeyframe() {
        capturer.queue.async { [self] in
            if keyframeGuard != nil {
                let pace = sender.paceBytesPerSecond
                let inFlight = pace > 0 ? UInt64(Double(lastKeyframeBytes.withLock { $0 }) / pace * 1e9) : 0
                if !keyframeGuard!.allow(now: hostTimeNs(), inFlightNs: inFlight) {
                    stats.withLock { $0.keyframesSuppressed += 1 }
                    return
                }
                // A new loss (not a repeat while the keyframe travels): evidence for the controller.
                if let (bitrate, pace, fec) = adaptation.withLock({ a -> (Double, Double, Double)? in
                    guard a != nil, a!.noteLoss(now: hostTimeNs()) else { return nil }
                    return (a!.bitrateMbps, a!.paceMbps, a!.fecRatio)
                }) {
                    sender.paceBytesPerSecond = pace * 1_000_000 / 8
                    sender.fecRatio = fec
                    encoderBitrate.withLock { $0 = bitrate }
                    encoder.setBitrate(bitrate)
                }
                // Recovery keyframe: coarse and small, so it gets through the link that just lost a
                // frame in a third of the time; the next P-frames sharpen it (EncoderLab --kfqp).
                encoder.requestKeyframe(minQP: Self.recoveryKeyframeQP(bitrateMbps: encoderBitrate.withLock { $0 }))
            } else {
                encoder.requestKeyframe()
            }
            let frameInterval = UInt64(1_000_000_000 / max(fps, 1))
            if let pb = lastPixelBuffer, hostTimeNs() &- lastFrameNs > frameInterval + frameInterval / 2 {
                lastFrameNs = hostTimeNs()
                submit(pb, captureNs: hostTimeNs())
            }
        }
    }

    /// Minimum QP for a loss-recovery keyframe (only honoured with low-latency rate control).
    /// Measured at 1440×900 (synthetic text + video, HEVC/H.264 with LLRC): QP 30 → 264 KB, 36 → 171 KB,
    /// 42 → 90 KB vs 346–570 KB unconstrained; within ~0.5 s quality is back to within ~1 dB.
    /// Env DD_RECOVERY_QP / defaults net.recoveryQP override (0 = off).
    static func recoveryKeyframeQP(bitrateMbps: Double) -> Int? {
        if let v = ProcessInfo.processInfo.environment["DD_RECOVERY_QP"].flatMap(Int.init) { return v > 0 ? v : nil }
        if let v = UserDefaults.standard.object(forKey: "net.recoveryQP") as? Int { return v > 0 ? v : nil }
        return bitrateMbps >= 25 ? 30 : bitrateMbps >= 10 ? 33 : 36
    }

    /// Releases a pipeline that was never started (e.g. replaced right after creation).
    func cancel() {
        encoder.invalidate()
        sender.cancel()
    }

    func takeStats() -> Stats {
        let dropped = encoder.droppedFrames.withLock { d -> Int in defer { d = 0 }; return d }
        return stats.withLock { s in
            var copy = s
            copy.encoderDropped = dropped
            s = Stats()
            return copy
        }
    }

    func stop() async {
        await capturer.stop()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            capturer.queue.async { [self] in
                lastPixelBuffer = nil
                waiting = nil
                encoder.invalidate()
                sendQueue?.sync {}
                sender.cancel()
                cont.resume()
            }
        }
    }
}
