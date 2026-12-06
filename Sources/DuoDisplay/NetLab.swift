import Foundation
import CoreMedia
import CoreGraphics
import CoreText
import VideoToolbox
import CryptoKit
import Network
import Darwin
import os

/// `DuoDisplay --netlab`: the real sender pipeline (StreamPipeline → encoder → pacing/FEC → sealed UDP)
/// streams synthetic screen content (scrolling text + a moving picture) over loopback through an
/// in-process impaired link (bottleneck rate with a drop-tail queue, delay, jitter + spikes, random
/// and burst loss, outages), into a receiver that does what ReceiverPipeline does (reassembly, FEC,
/// keyframe/loss gate, keyframe requests, one report per second) with a hardware decoder.
/// Nothing on the real network changes: everything stays on 127.0.0.1.
///
///   DuoDisplay --netlab [--scenario a,b] [--mode legacy,abr,abrfec] [--seconds 20] [--codec hevc|h264]
///                       [--size 1440x900] [--json file]
enum NetLab {
    // MARK: Scenarios

    struct Impairment {
        var name: String
        var note: String
        var rateMbps: (Double) -> Double = { _ in 1000 }
        var queueMs: Double = 60
        var delayMs: Double = 2
        /// Random extra delay per datagram (exponential), delivered in order.
        var jitterMeanMs: Double = 0
        /// Airtime stalls (another station / the AP busy): the link sends nothing for `stallMs`,
        /// Poisson-distributed at `stallsPerSecond`.
        var stallsPerSecond: Double = 0
        var stallMs: Double = 0
        var loss: Double = 0
        var burst: (meanLength: Double, rate: Double)?
        var outages: [(start: Double, length: Double)] = []
    }

    static let scenarios: [Impairment] = [
        Impairment(name: "clean", note: "300 Mbit/s, 2 ms, no loss", rateMbps: { _ in 300 }),
        Impairment(name: "wifi24", note: "2.4 GHz-like: 25 Mbit/s bottleneck, 80 ms queue, 3 ms, jitter 0.3 ms, 2 stalls/s × 25 ms, 0.5 % loss",
                   rateMbps: { _ in 25 }, queueMs: 80, delayMs: 3, jitterMeanMs: 0.3, stallsPerSecond: 2, stallMs: 25, loss: 0.005),
        Impairment(name: "loss2", note: "100 Mbit/s, 2 % random loss", rateMbps: { _ in 100 }, loss: 0.02),
        Impairment(name: "burst", note: "100 Mbit/s, 1 % loss in bursts of ~8 datagrams", rateMbps: { _ in 100 },
                   burst: (8, 0.01)),
        Impairment(name: "step", note: "bandwidth 60 → 12 Mbit/s (at 1/3) → 60 (at 2/3), 60 ms queue",
                   rateMbps: { t in t < labSeconds / 3 || t >= labSeconds * 2 / 3 ? 60 : 12 }),
        Impairment(name: "outage", note: "100 Mbit/s, link dead for 1 s at 40 %", rateMbps: { _ in 100 },
                   outages: [(labSeconds * 0.4, 1.0)]),
        Impairment(name: "jitter", note: "100 Mbit/s, 120 ms queue, jitter 1 ms, 4 stalls/s × 60 ms", rateMbps: { _ in 100 },
                   queueMs: 120, jitterMeanMs: 1, stallsPerSecond: 4, stallMs: 60),
    ]

    enum Mode: String, CaseIterable {
        case legacy   // 1.5.0.2 network mode: 40 Mbit/s fixed, paced 120, no FEC, no ABR
        case abr      // adaptive bitrate + pacing + keyframe guard, no FEC
        case abrfec   // adaptive + FEC
    }

    nonisolated(unsafe) static var labSeconds: Double = 20

    // MARK: Entry

    static func run() -> Bool {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        labSeconds = value("--seconds").flatMap(Double.init) ?? 20
        let wanted = value("--scenario").map { Set($0.split(separator: ",").map(String.init)) }
        let modes = value("--mode").map { $0.split(separator: ",").compactMap { Mode(rawValue: String($0)) } } ?? Mode.allCases
        let codec: VideoCodec = value("--codec") == "h264" ? .h264 : .hevc
        let size = value("--size").map { $0.split(separator: "x").compactMap { Int($0) } } ?? [1440, 900]
        let (w, h) = (size.count == 2 ? size[0] : 1440, size.count == 2 ? size[1] : 900)
        let json = value("--json")

        print("DuoDisplay network lab: \(codec.label) \(w)×\(h)@60, \(Int(labSeconds)) s per run, loopback only")
        let content = Content(width: w, height: h, video: value("--video").flatMap(Double.init) ?? 0.25)
        print("content: scrolling text + \(content.videoSize.0)×\(content.videoSize.1) video block\n")
        var lines: [String] = []
        for scenario in scenarios where wanted?.contains(scenario.name) ?? true {
            print("■ \(scenario.name): \(scenario.note)")
            for mode in modes {
                let r = runOne(scenario: scenario, mode: mode, codec: codec, content: content)
                print(r.summary)
                lines.append(r.json)
            }
            print("")
        }
        if let json {
            try? lines.joined(separator: "\n").appending("\n").write(toFile: json, atomically: true, encoding: .utf8)
            print("results → \(json)")
        }
        return true
    }

    // MARK: Synthetic screen

    /// Scrolling text (real glyphs, so quality numbers mean something) and a moving picture block.
    final class Content {
        let width: Int, height: Int
        private let page: [UInt8]      // luma, video range, width × pageHeight
        private let pageHeight: Int

        /// Size of the "video" block (0×0 = text only).
        let videoSize: (Int, Int)
        static let texture: [UInt8] = {
            var seed: UInt32 = 12345
            return (0..<(256 * 256)).map { k in
                seed = seed &* 1664525 &+ 1013904223
                let (x, y) = (k % 256, k / 256)
                return UInt8(40 + ((x * 3 + y * 5) % 120) / 2 + Int(seed >> 26))
            }
        }()

        init(width: Int, height: Int, video: Double = 0.25) {
            self.width = width
            self.height = height
            videoSize = (Int(Double(width) * video.squareRoot()) & ~1, Int(Double(height) * video.squareRoot()) & ~1)
            pageHeight = height * 3
            let ctx = CGContext(data: nil, width: width, height: pageHeight, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: pageHeight))
            let font = CTFontCreateWithName("Helvetica" as CFString, 13, nil)
            let words = "the quick brown fox jumps over the lazy dog while DuoDisplay streams a Retina screen over Wi-Fi 0123456789 latency bitrate parity keyframe".split(separator: " ")
            var y = pageHeight - 20
            var line = 0
            while y > 10 {
                var text = ""
                var k = line * 7
                while text.count < width / 8 { text += words[k % words.count] + " "; k += 3 }
                let attr = NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font])
                let ctLine = CTLineCreateWithAttributedString(attr)
                ctx.textPosition = CGPoint(x: 12 + (line % 3) * 6, y: y)
                CTLineDraw(ctLine, ctx)
                y -= 18
                line += 1
            }
            let raw = ctx.data!.assumingMemoryBound(to: UInt8.self)
            page = (0..<(width * pageHeight)).map { UInt8(16 + Int(raw[$0]) * 219 / 255) }
        }

        /// Writes frame `i`'s luma into `dst` (rows of `stride`).
        func renderLuma(_ i: Int, into dst: UnsafeMutablePointer<UInt8>, stride: Int) {
            let scroll = (i * 3) % (pageHeight - height)
            page.withUnsafeBufferPointer { p in
                for row in 0..<height {
                    (dst + row * stride).update(from: p.baseAddress! + (row + scroll) * width, count: width)
                }
            }
            // "Video": a detailed texture panning inside a block, plus fresh grain every frame
            // (incompressible, like film grain / camera noise): the encoder always has a use for
            // more bits, so it runs at its target like during video playback.
            let bw = videoSize.0, bh = videoSize.1
            let bx = width / 2 - bw / 2, by = height / 2 - bh / 2
            var seed = UInt32(truncatingIfNeeded: i &* 2654435761)
            for r in 0..<bh {
                let rowPtr = dst + (by + r) * stride + bx
                for c in 0..<bw {
                    seed = seed &* 1664525 &+ 1013904223
                    let tex = Int(Self.texture[((r + i) & 255) * 256 + ((c + i * 2) & 255)])
                    rowPtr[c] = UInt8(clamping: tex + Int(seed >> 28) - 8)
                }
            }
        }

        func makeFrame(_ i: Int, pool: CVPixelBufferPool) -> CVPixelBuffer? {
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { return nil }
            CVPixelBufferLockBaseAddress(pb, [])
            renderLuma(i, into: CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self),
                       stride: CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
            memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * height / 2)
            CVPixelBufferUnlockBaseAddress(pb, [])
            return pb
        }

        /// PSNR (dB) of a decoded NV12 frame's luma against frame `i`.
        func psnr(_ decoded: CVPixelBuffer, frame i: Int, scratch: inout [UInt8]) -> Double? {
            guard CVPixelBufferGetWidthOfPlane(decoded, 0) >= width, CVPixelBufferGetHeightOfPlane(decoded, 0) >= height else { return nil }
            if scratch.count != width * height { scratch = [UInt8](repeating: 0, count: width * height) }
            scratch.withUnsafeMutableBufferPointer { renderLuma(i, into: $0.baseAddress!, stride: width) }
            CVPixelBufferLockBaseAddress(decoded, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
            let y = CVPixelBufferGetBaseAddressOfPlane(decoded, 0)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
            var sse: UInt64 = 0
            scratch.withUnsafeBufferPointer { src in
                for r in 0..<height {
                    let a = src.baseAddress! + r * width, b = y + r * stride
                    var rowSum: UInt64 = 0
                    for c in 0..<width { let d = Int(a[c]) - Int(b[c]); rowSum &+= UInt64(d * d) }
                    sse &+= rowSum
                }
            }
            let mse = Double(sse) / Double(width * height)
            return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
        }
    }

    // MARK: Impaired link (UDP relay on loopback)

    final class ImpairedLink {
        struct Counters { var received = 0, delivered = 0, deliveredBytes = 0, dropLoss = 0, dropBurst = 0, dropQueue = 0, dropOutage = 0 }
        let port: UInt16
        private let inFd: Int32, outFd: Int32
        private var target = sockaddr_in()
        private let model: Impairment
        private let t0 = hostTimeNs()
        private let queue = OSAllocatedUnfairLock(initialState: [(UInt64, Data)]())
        private let running = OSAllocatedUnfairLock(initialState: true)
        let counters = OSAllocatedUnfairLock(initialState: Counters())
        private var rng = SystemRandomNumberGenerator()
        private var bottleneckFreeNs: UInt64 = 0
        private var lastDeliveryNs: UInt64 = 0
        private var burstBad = false
        private var nextStallNs: UInt64 = 0

        init(model: Impairment, toPort: UInt16) {
            self.model = model
            let inFd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            let outFd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            self.inFd = inFd
            self.outFd = outFd
            var size: Int32 = 8 << 20
            setsockopt(inFd, SOL_SOCKET, SO_RCVBUF, &size, 4)
            setsockopt(outFd, SOL_SOCKET, SO_SNDBUF, &size, 4)
            var tv = timeval(tv_sec: 0, tv_usec: 10_000)
            setsockopt(inFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(inFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(inFd, $0, &len) } }
            port = UInt16(bigEndian: addr.sin_port)
            var t = addr
            t.sin_port = toPort.bigEndian
            target = t
            let rx = Thread { [unowned self] in self.receiveLoop() }
            rx.qualityOfService = .userInteractive
            rx.start()
            let tx = Thread { [unowned self] in self.deliverLoop() }
            tx.qualityOfService = .userInteractive
            tx.start()
        }

        func stop() { running.withLock { $0 = false } }

        private func uniform() -> Double { Double(UInt64.random(in: 0..<(1 << 53), using: &rng)) / Double(1 << 53) }

        private func receiveLoop() {
            var buf = [UInt8](repeating: 0, count: 9216)
            while running.withLock({ $0 }) {
                let n = buf.withUnsafeMutableBytes { recv(inFd, $0.baseAddress, 9216, 0) }
                guard n > 0 else { continue }
                let now = hostTimeNs()
                let t = Double(now &- t0) / 1e9
                counters.withLock { $0.received += 1 }
                if model.outages.contains(where: { t >= $0.start && t < $0.start + $0.length }) {
                    counters.withLock { $0.dropOutage += 1 }; continue
                }
                if model.loss > 0 && uniform() < model.loss { counters.withLock { $0.dropLoss += 1 }; continue }
                if let b = model.burst {
                    let pBG = 1 / b.meanLength
                    let pGB = b.rate * pBG / (1 - b.rate)
                    burstBad = burstBad ? uniform() >= pBG : uniform() < pGB
                    if burstBad { counters.withLock { $0.dropBurst += 1 }; continue }
                }
                if model.stallsPerSecond > 0 {
                    if nextStallNs == 0 { nextStallNs = now &+ UInt64(-log(max(1e-9, uniform())) / model.stallsPerSecond * 1e9) }
                    if now >= nextStallNs {
                        bottleneckFreeNs = max(bottleneckFreeNs, now &+ UInt64(model.stallMs * 1e6))
                        nextStallNs = now &+ UInt64(-log(max(1e-9, uniform())) / model.stallsPerSecond * 1e9)
                    }
                }
                // Bottleneck: serialize at the current rate; drop-tail when the queue holds > queueMs.
                let rate = max(0.1, model.rateMbps(t)) * 1e6
                let start = max(now, bottleneckFreeNs)
                if Double(start &- now) / 1e6 > model.queueMs { counters.withLock { $0.dropQueue += 1 }; continue }
                bottleneckFreeNs = start &+ UInt64(Double(n * 8) / rate * 1e9)
                let extra = model.jitterMeanMs > 0 ? -log(max(1e-9, uniform())) * model.jitterMeanMs : 0
                // FIFO like a real link: a delayed datagram holds back the ones behind it.
                let delivery = max(lastDeliveryNs, bottleneckFreeNs &+ UInt64((model.delayMs + extra) * 1e6))
                lastDeliveryNs = delivery
                let data = Data(buf[0..<n])
                queue.withLock { $0.append((delivery, data)) }
            }
            close(inFd)
        }

        private func deliverLoop() {
            var head = 0
            var pending: [(UInt64, Data)] = []
            while running.withLock({ $0 }) || head < pending.count {
                if head >= pending.count {
                    pending = queue.withLock { q in let p = q; q.removeAll(keepingCapacity: true); return p }
                    head = 0
                    if pending.isEmpty { usleep(100); continue }
                }
                let (when, data) = pending[head]
                let now = hostTimeNs()
                if when > now { usleep(useconds_t(min(200, (when - now) / 1000))); continue }
                data.withUnsafeBytes { raw in
                    withUnsafePointer(to: &target) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            _ = sendto(outFd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                counters.withLock { $0.delivered += 1; $0.deliveredBytes += data.count }
                head += 1
            }
            close(outFd)
        }
    }

    // MARK: One run

    struct Result {
        var summary: String
        var json: String
    }

    private final class Receiver {
        let assembler = FrameAssembler()
        let gate = FrameGate()
        var decoder: VTDecompressionSession?
        var format: CMFormatDescription?
        var lastKeyRequestNs: UInt64 = 0
        var lastTickNs: UInt64 = 0
        // stats (receive thread)
        var lostThisSecond = 0
        var keyRequestsThisSecond = 0
        var keyRequestsTotal = 0
        var lostTotal = 0
        var bytesThisSecond = 0
        var gated = 0          // complete frames thrown away while waiting for a keyframe
    }

    private struct Decoded {
        var latencies: [Double] = []
        var secondLatencies: [Double] = []
        var times: [UInt64] = []
        var psnr: [Double] = []
        var decodeErrors = 0
    }

    private static func runOne(scenario: Impairment, mode: Mode, codec: VideoCodec, content: Content) -> Result {
        let fps = 60
        let key = SymmetricKey(size: .bits256)
        let udp = UDPReceiver()
        try? udp.start()
        udp.setOpener(MediaOpener(key: key))
        let link = ImpairedLink(model: scenario, toPort: udp.port)

        var config: NetworkAdaptation.Config?
        if mode != .legacy {
            var c = NetworkAdaptation.Config()
            c.ceilingMbps = 40
            c.fecAvailable = mode == .abrfec
            let env = ProcessInfo.processInfo.environment
            if let v = env["DD_PACE_FACTOR"].flatMap(Double.init) { c.paceFactor = v }
            if let v = env["DD_PACE_MIN"].flatMap(Double.init) { c.paceMinMbps = v }
            config = c
        }
        guard let pipeline = try? StreamPipeline(
            codec: codec, width: content.width, height: content.height, fps: fps, bitrateMbps: 40,
            host: "127.0.0.1", port: link.port, session: 1, datagramSize: 1436, interface: nil,
            sealer: MediaSealer(key: key), paceMbps: 120, lowLatencyRateControl: true, adaptation: config) else {
            return Result(summary: "  ✗ \(mode.rawValue): encoder failed", json: "{}")
        }
        pipeline.startWithoutCapture()
        let controlDelay = DispatchTimeInterval.microseconds(Int(scenario.delayMs * 1000))
        let control = DispatchQueue(label: "netlab.control")

        // Receiver (ReceiverPipeline's logic)
        let rx = Receiver()
        // New receivers wait 150 ms for a stalled frame on a network link; 1.5.0.2 waited 50 ms.
        if mode != .legacy { rx.assembler.staleAfterNs = 150_000_000 }
        let decoded = OSAllocatedUnfairLock(initialState: Decoded())
        let captureIndex = OSAllocatedUnfairLock(initialState: [UInt64: Int]())
        let psnrQueue = DispatchQueue(label: "netlab.psnr", qos: .utility)
        var psnrScratch: [UInt8] = []
        let decodedCount = OSAllocatedUnfairLock(initialState: 0)

        func requestKeyframe() {
            let now = hostTimeNs()
            guard now &- rx.lastKeyRequestNs > 100_000_000 else { return }
            rx.lastKeyRequestNs = now
            rx.keyRequestsThisSecond += 1
            rx.keyRequestsTotal += 1
            control.asyncAfter(deadline: .now() + controlDelay) { pipeline.requestKeyframe() }
        }
        rx.assembler.onLoss = {
            rx.lostThisSecond += 1; rx.lostTotal += 1
            rx.gate.markLoss(); requestKeyframe()
        }
        rx.assembler.onFrame = { data, lost in
            if lost { rx.lostThisSecond += 1; rx.lostTotal += 1 }
            switch rx.gate.process(data, lossBefore: lost) {
            case .invalid: decoded.withLock { $0.decodeErrors += 1 }
            case .needKeyframe: rx.gated += 1; requestKeyframe()
            case let .sample(sample, captureNs, _):
                guard let f = CMSampleBufferGetFormatDescription(sample) else { return }
                if rx.decoder == nil || !(rx.format.map { CMFormatDescriptionEqual($0, otherFormatDescription: f) } ?? false) {
                    if let d = rx.decoder { VTDecompressionSessionInvalidate(d) }
                    rx.decoder = nil
                    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                    let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
                    VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: spec as CFDictionary,
                                                 imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                                 decompressionSessionOut: &rx.decoder)
                    if let d = rx.decoder { VTSessionSetProperty(d, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
                    rx.format = f
                }
                guard let d = rx.decoder else { return }
                let status = VTDecompressionSessionDecodeFrame(d, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) {
                    status, _, image, _, _ in
                    let now = hostTimeNs()
                    guard status == noErr, let image else { decoded.withLock { $0.decodeErrors += 1 }; return }
                    let ms = Double(now &- captureNs) / 1e6
                    decoded.withLock { $0.latencies.append(ms); $0.secondLatencies.append(ms); $0.times.append(now) }
                    let n = decodedCount.withLock { $0 += 1; return $0 }
                    if n % 12 == 0, let index = captureIndex.withLock({ $0[captureNs] }) {
                        psnrQueue.async {
                            if let p = content.psnr(image, frame: index, scratch: &psnrScratch) { decoded.withLock { $0.psnr.append(p) } }
                        }
                    }
                }
                if status != noErr { rx.gate.markLoss(); requestKeyframe() }
            }
        }
        udp.onDatagram = { buf in
            guard buf.count > DD.chunkHeaderSize, buf[1] == 1 else { return }
            rx.bytesThisSecond += buf.count
            if buf[0] == DD.fecMagic { rx.assembler.ingestParity(buf, now: hostTimeNs()) }
            else if buf[0] == DD.magic { rx.assembler.ingest(buf, now: hostTimeNs()) }
        }
        udp.onTick = {
            let now = hostTimeNs()
            guard now &- rx.lastTickNs > 5_000_000 else { return }
            rx.lastTickNs = now
            rx.assembler.expireStale(now: now)
            if rx.gate.waitingForKeyframe && now &- rx.lastKeyRequestNs > 300_000_000 { requestKeyframe() }
        }

        // Source
        var pool: CVPixelBufferPool?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: content.width, kCVPixelBufferHeightKey: content.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let total = Int(labSeconds * Double(fps))
        var frameIndex = 0
        let finished = DispatchSemaphore(value: 0)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: pipeline.captureQueue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / fps), leeway: .microseconds(500))
        timer.setEventHandler {
            guard frameIndex < total else { timer.cancel(); finished.signal(); return }
            if let pb = content.makeFrame(frameIndex, pool: pool!) {
                let ns = hostTimeNs()
                captureIndex.withLock { $0[ns] = frameIndex }
                pipeline.feed(pb, captureNs: ns)
            }
            frameIndex += 1
        }

        // Once a second: the receiver's report (after the control delay), and a log line.
        var perSecond: [String] = []
        var lastLink = ImpairedLink.Counters()
        var sentBytesTotal = 0, keyframesTotal = 0, suppressedTotal = 0, recoveredTotal = 0, skippedTotal = 0, encDroppedTotal = 0
        let usage0 = rusage()
        let wall0 = hostTimeNs()
        var second = 0
        var lastReportNs = hostTimeNs()
        // On the receive thread, like ReceiverPipeline.emitStats.
        let report = {
            second += 1
            let lat = decoded.withLock { d -> [Double] in let l = d.secondLatencies; d.secondLatencies.removeAll(); return l }
            let lost = rx.lostThisSecond; rx.lostThisSecond = 0
            let kreq = rx.keyRequestsThisSecond; rx.keyRequestsThisSecond = 0
            let recovered = rx.assembler.takeRecovered()
            recoveredTotal += recovered
            let report = NetworkAdaptation.Report(
                lostFrames: lost, latencyMs: lat.isEmpty ? nil : lat.reduce(0, +) / Double(lat.count),
                latencyMaxMs: lat.max(), fps: Double(lat.count), fecRecovered: recovered,
                receivedMbps: Double(rx.bytesThisSecond) * 8 / 1e6)
            rx.bytesThisSecond = 0
            control.asyncAfter(deadline: .now() + controlDelay) { pipeline.handleReceiverReport(report) }
            let s = pipeline.takeStats()
            sentBytesTotal += s.bytes; keyframesTotal += s.keyframes; suppressedTotal += s.keyframesSuppressed
            skippedTotal += s.skipped; encDroppedTotal += s.encoderDropped
            let c = link.counters.withLock { $0 }
            let deliveredMbps = Double(c.deliveredBytes - lastLink.deliveredBytes) * 8 / 1e6
            let drops = (c.dropLoss + c.dropBurst + c.dropQueue + c.dropOutage) - (lastLink.dropLoss + lastLink.dropBurst + lastLink.dropQueue + lastLink.dropOutage)
            lastLink = c
            let t = pipeline.tuning
            perSecond.append(String(format: "%2d target %5.1f sent %5.1f link %5.1f Mbit/s · drops %3d · fps %2d · lat %5.1f/%5.1f · lost %d · kreq %d · kf %d · FEC %2.0f%% fixed %d",
                                    second, t.bitrateMbps, Double(s.bytes) * 8 / 1e6, deliveredMbps, drops, lat.count,
                                    report.latencyMs ?? .nan, report.latencyMaxMs ?? .nan, lost, kreq, s.keyframes, t.fecRatio * 100, recovered))
        }
        let tick = udp.onTick
        udp.onTick = {
            tick?()
            let now = hostTimeNs()
            if now &- lastReportNs >= 1_000_000_000 { lastReportNs = now; report() }
        }
        timer.resume()
        finished.wait()
        Thread.sleep(forTimeInterval: 0.5)
        let wall = Double(hostTimeNs() &- wall0) / 1e9
        let usage1 = rusage()
        let cpu = (usage1 - usage0) / wall * 100
        udp.stop()
        link.stop()
        pipeline.cancel()
        psnrQueue.sync {}
        Thread.sleep(forTimeInterval: 0.1)

        let s = pipeline.takeStats()
        sentBytesTotal += s.bytes; keyframesTotal += s.keyframes; suppressedTotal += s.keyframesSuppressed
            skippedTotal += s.skipped; encDroppedTotal += s.encoderDropped
        let d = decoded.withLock { $0 }
        let c = link.counters.withLock { $0 }
        let sorted = d.latencies.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? .nan : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        // Freezes: the content changes every frame, so a gap > 100 ms between decoded frames is a visible stall.
        var freezes = 0, frozenMs = 0.0, longest = 0.0
        for (a, b) in zip(d.times, d.times.dropFirst()) {
            let gap = Double(b &- a) / 1e6
            if gap > 100 { freezes += 1; frozenMs += gap; longest = max(longest, gap) }
        }
        let psnrAvg = d.psnr.isEmpty ? .nan : d.psnr.reduce(0, +) / Double(d.psnr.count)
        let psnrLow = d.psnr.sorted().first ?? .nan
        let drops = c.dropLoss + c.dropBurst + c.dropQueue + c.dropOutage
        let summary = String(format: """
              %-7@ shown %4d/%d (%.0f fps) · latency p50 %5.1f p95 %6.1f p99 %6.1f max %6.1f ms · freezes %d (%.0f ms, longest %.0f) · \
            sent %.1f Mbit/s · link drops %d (queue %d) · lost frames %d · kf %d / req %d / ignored %d · FEC repaired %d · PSNR %.1f (min %.1f) dB · CPU %.0f %% \
            · not shown: skipped %d, encoder-dropped %d, waiting-for-keyframe %d
            """,
            mode.rawValue as NSString, d.latencies.count, total, Double(d.latencies.count) / labSeconds,
            pct(0.5), pct(0.95), pct(0.99), sorted.last ?? .nan, freezes, frozenMs, longest,
            Double(sentBytesTotal) * 8 / 1e6 / labSeconds, drops, c.dropQueue, rx.lostTotal, keyframesTotal, rx.keyRequestsTotal,
            suppressedTotal, recoveredTotal, psnrAvg, psnrLow, cpu, skippedTotal, encDroppedTotal, rx.gated)
        let verbose = CommandLine.arguments.contains("--verbose")
        let full = verbose ? summary + "\n" + perSecond.map { "        " + $0 }.joined(separator: "\n") : summary
        let obj: [String: Any] = [
            "scenario": scenario.name, "mode": mode.rawValue, "codec": codec.label, "width": content.width, "height": content.height,
            "seconds": labSeconds, "frames": total, "shown": d.latencies.count,
            "p50": pct(0.5), "p95": pct(0.95), "p99": pct(0.99), "max": sorted.last ?? -1,
            "freezes": freezes, "frozenMs": frozenMs, "longestFreezeMs": longest,
            "sentMbps": Double(sentBytesTotal) * 8 / 1e6 / labSeconds, "linkDrops": drops, "queueDrops": c.dropQueue,
            "lostFrames": rx.lostTotal, "keyframes": keyframesTotal, "keyframeRequests": rx.keyRequestsTotal,
            "keyframeRequestsIgnored": suppressedTotal, "fecRepaired": recoveredTotal, "paritySent": pipeline.paritySent,
            "psnr": psnrAvg.isNaN ? -1 : psnrAvg, "psnrMin": psnrLow.isNaN ? -1 : psnrLow, "cpuPercent": cpu,
            "encoder": pipeline.encoderTelemetry, "skipped": skippedTotal, "encoderDropped": encDroppedTotal, "gated": rx.gated, "decodeErrors": d.decodeErrors, "perSecond": perSecond,
        ]
        let clean = obj.mapValues { v -> Any in
            if let d = v as? Double, !d.isFinite { return -1 }
            return v
        }
        let json = (try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return Result(summary: full, json: json)
    }

    private static func rusage() -> Double {
        var u = Darwin.rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
}

/// `DuoDisplay --fectest`: byte-exact FEC check. Random frames of 1…400 datagrams go through the real
/// sender and the real assembler over loopback with chosen datagrams dropped: every pattern FEC can
/// repair (≤ 1 loss per interleaved group, parity included) must come out identical; patterns it
/// cannot (2 in one group) must be reported as lost, never delivered corrupt.
enum FECTest {
    static func run() -> Bool {
        let key = SymmetricKey(size: .bits256)
        let udp = UDPReceiver()
        guard (try? udp.start()) != nil else { print("✗ UDP"); return false }
        udp.setOpener(MediaOpener(key: key))
        let assembler = FrameAssembler()
        let got = OSAllocatedUnfairLock(initialState: [Data]())
        let lostEvents = OSAllocatedUnfairLock(initialState: 0)
        assembler.onFrame = { data, _ in got.withLock { $0.append(data) } }
        assembler.onLoss = { lostEvents.withLock { $0 += 1 } }
        udp.onDatagram = { buf in
            if buf[0] == DD.fecMagic { assembler.ingestParity(buf, now: hostTimeNs()) } else { assembler.ingest(buf, now: hostTimeNs()) }
        }
        udp.onTick = { assembler.expireStale(now: hostTimeNs()) }
        let sender = UDPVideoSender(host: "127.0.0.1", port: udp.port, session: 1, datagramSize: 1436, interface: nil,
                                    sealer: MediaSealer(key: key))
        sender.fecRatio = 0.2
        let chunk = 1436 - DD.chunkHeaderSize - MediaCrypto.overhead
        var ok = true, repairable = 0, repaired = 0, unrepairable = 0, corrupt = 0
        var drops: Set<Int> = []
        sender.dropFilter = { _, index in drops.contains(index) }
        var rng = SystemRandomNumberGenerator()
        for count in [1, 2, 3, 5, 10, 11, 37, 100, 399] {
            let groups = FEC.groups(count: count, ratio: 0.2)
            let tail = Int.random(in: 1...chunk, using: &rng)
            let size = (count - 1) * chunk + tail
            var cases: [(String, Set<Int>, Bool)] = [("none", [], true), ("last chunk", [count - 1], true),
                                                      ("first chunk", [0], true), ("parity only", [-1], true)]
            if groups > 1 {
                cases.append(("burst of \(groups)", Set((0..<min(groups, count)).map { $0 }), true))
                cases.append(("one per group + other groups' parity", Set([0] + (1..<groups).map { -1 - $0 }), true))
            }
            if count > groups { cases.append(("two in group 0", [0, groups], false)) }
            if count == 1 { cases.append(("data + parity", [0, -1], false)) }
            for (name, pattern, fixable) in cases {
                let payload = Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &rng) })
                got.withLock { $0.removeAll() }
                let lostBefore = lostEvents.withLock { $0 }
                drops = pattern
                sender.send(payload)
                drops = []
                // A second frame afterwards completes/expires the first one, like a live stream.
                sender.send(Data([0x42]))
                Thread.sleep(forTimeInterval: 0.25)
                let frames = got.withLock { $0 }
                let delivered = frames.first { $0.count == payload.count }
                let lost = lostEvents.withLock { $0 } > lostBefore || frames.contains { $0.count == 1 } && delivered == nil
                let pass: Bool
                if fixable {
                    repairable += 1
                    pass = delivered == payload
                    if pass && !pattern.isEmpty && pattern != [-1] { repaired += 1 }
                } else {
                    unrepairable += 1
                    if let d = delivered, d != payload { corrupt += 1 }
                    pass = delivered == nil && lost
                }
                if !pass { ok = false; print("  ✗ \(count) chunks (\(groups) parity), \(name)") }
            }
        }
        udp.stop()
        sender.cancel()
        print("FEC: \(repairable) repairable patterns (\(repaired) needed a repair), \(unrepairable) unrepairable, \(corrupt) corrupt deliveries")
        print(ok ? "RESULT: OK" : "RESULT: FAILED")
        return ok
    }
}
