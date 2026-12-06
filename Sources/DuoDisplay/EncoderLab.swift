import Foundation
import CoreMedia
import VideoToolbox
import os

/// `DuoDisplay --encoderlab [--size 1440x900] [--seconds 4]`: H.264 vs HEVC, with and without
/// VideoToolbox' low-latency rate control, at several bitrates, on the network lab's synthetic
/// screen (scrolling text + video block). For each: what VideoToolbox actually gave us (encoder ID,
/// hardware, low-latency mode accepted or refused), encode time, P-frame and keyframe sizes, achieved
/// bitrate, how fast a bitrate cut takes effect, and quality (luma PSNR after decoding). No network.
enum EncoderLab {
    static func run() -> Bool {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let size = value("--size").map { $0.split(separator: "x").compactMap { Int($0) } } ?? [1440, 900]
        let (w, h) = (size.count == 2 ? size[0] : 1440, size.count == 2 ? size[1] : 900)
        let seconds = value("--seconds").flatMap(Double.init) ?? 4
        let bitrates = value("--bitrates").map { $0.split(separator: ",").compactMap { Double($0) } } ?? [8, 20, 40]
        let content = NetLab.Content(width: w, height: h, video: value("--video").flatMap(Double.init) ?? 0.25)
        print("Encoder lab: \(w)×\(h)@60, \(Int(seconds)) s each, keyframe forced every second, bitrate halved at 50 %")
        print("content: scrolling text + \(content.videoSize.0)×\(content.videoSize.1) video block\n")
        if args.contains("--kfqp") { return runKeyframeQP(content: content, seconds: seconds) }
        var rows: [String] = []
        for codec in [VideoCodec.hevc, .h264] {
            for llrc in [false, true] {
                for mbps in bitrates {
                    let r = runOne(codec: codec, llrc: llrc, mbps: mbps, seconds: seconds, content: content)
                    print(r)
                    rows.append(r)
                }
            }
        }
        if let path = value("--out") { try? rows.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8) }
        return true
    }

    /// Recovery keyframes with a raised minimum QP: size of the keyframe, its quality, and the
    /// quality 100 ms / 500 ms later. Plus: does the encoder accept long-term references (LTR)?
    private static func runKeyframeQP(content: NetLab.Content, seconds: Double) -> Bool {
        let fps = 60
        print("Recovery keyframes with a raised minimum QP (keyframe every second from 1 s on)\n")
        for codec in [VideoCodec.hevc, .h264] {
            for llrc in [true, false] {
                for mbps in [8.0, 20.0] {
                    for qp in [0, 30, 36, 42] {
                        guard let encoder = try? VideoEncoder(codec: codec, width: content.width, height: content.height, fps: fps,
                                                               bitrateMbps: mbps, lowLatencyRateControl: llrc) else { continue }
                        let ltr = qp == 0 ? encoder.enableLTR() : false
                        let frames = OSAllocatedUnfairLock(initialState: [(index: Int, bytes: Int, key: Bool)]())
                        let psnr = OSAllocatedUnfairLock(initialState: [Int: Double]())
                        let indexOf = OSAllocatedUnfairLock(initialState: [UInt64: Int]())
                        let gate = FrameGate()
                        var decoder: VTDecompressionSession?
                        var scratch: [UInt8] = []
                        let decodeQueue = DispatchQueue(label: "kfqp.decode")
                        encoder.onEncoded = { payload, key, _, captureNs in
                            let index = indexOf.withLock { $0[captureNs] } ?? -1
                            frames.withLock { $0.append((index, payload.count, key)) }
                            decodeQueue.async {
                                guard case let .sample(sample, _, _) = gate.process(payload, lossBefore: false),
                                      let f = CMSampleBufferGetFormatDescription(sample) else { return }
                                if decoder == nil {
                                    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                                    VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil,
                                                                 imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                                                 decompressionSessionOut: &decoder)
                                }
                                guard let decoder else { return }
                                VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
                                    let phase = index % fps
                                    guard st == noErr, let img, index >= fps, phase == 0 || phase == 6 || phase == 30 else { return }
                                    if let p = content.psnr(img, frame: index, scratch: &scratch) { psnr.withLock { $0[index] = p } }
                                }
                            }
                        }
                        var pool: CVPixelBufferPool?
                        let attrs: [CFString: Any] = [
                            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            kCVPixelBufferWidthKey: content.width, kCVPixelBufferHeightKey: content.height,
                            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                        ]
                        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
                        let total = Int(seconds * Double(fps))
                        var i = 0
                        let done = DispatchSemaphore(value: 0)
                        let q = DispatchQueue(label: "kfqp", qos: .userInteractive)
                        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: q)
                        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / fps), leeway: .microseconds(500))
                        timer.setEventHandler {
                            guard i < total else { timer.cancel(); done.signal(); return }
                            if i >= fps && i % fps == 0 { encoder.requestKeyframe(minQP: qp > 0 ? qp : nil) }
                            if let pb = content.makeFrame(i, pool: pool!) {
                                let ns = hostTimeNs()
                                indexOf.withLock { $0[ns] = i }
                                encoder.encode(pb, captureNs: ns)
                            }
                            i += 1
                        }
                        timer.resume()
                        done.wait()
                        Thread.sleep(forTimeInterval: 0.3)
                        encoder.invalidate()
                        decodeQueue.sync {}
                        if let decoder { VTDecompressionSessionWaitForAsynchronousFrames(decoder); VTDecompressionSessionInvalidate(decoder) }
                        let f = frames.withLock { $0 }
                        let keys = f.filter { $0.key && $0.index >= fps }.map { Double($0.bytes) / 1024 }
                        let p = psnr.withLock { $0 }
                        func avg(_ phase: Int) -> Double {
                            let v = p.filter { $0.key % fps == phase }.map(\.value)
                            return v.isEmpty ? .nan : v.reduce(0, +) / Double(v.count)
                        }
                        let pAvg = f.filter { !$0.key }.map { Double($0.bytes) / 1024 }
                        print(String(format: "%@ %@ %2.0f Mbit/s minQP %2d · keyframe avg %4.0f KB (P avg %.1f KB) · PSNR keyframe %.1f, +100 ms %.1f, +500 ms %.1f dB%@",
                                     codec.label as NSString, (llrc ? "LLRC" : "std ") as NSString, mbps, qp,
                                     keys.isEmpty ? .nan : keys.reduce(0, +) / Double(keys.count),
                                     pAvg.isEmpty ? .nan : pAvg.reduce(0, +) / Double(pAvg.count),
                                     avg(0), avg(6), avg(30),
                                     (qp == 0 ? " · LTR \(ltr ? "accepted" : "refused"), tokens \(encoder.ltrTokens.withLock { $0 })" : "") as NSString))
                    }
                }
            }
        }
        return true
    }

    private struct Frame { var bytes: Int; var keyframe: Bool; var encodeMs: Double; var index: Int; var afterCut: Bool }

    private static func runOne(codec: VideoCodec, llrc: Bool, mbps: Double, seconds: Double, content: NetLab.Content) -> String {
        let fps = 60
        let label = String(format: "%@ %@ %4.0f Mbit/s", codec.label as NSString, (llrc ? "LLRC" : "std ") as NSString, mbps)
        let encoder: VideoEncoder
        do {
            encoder = try VideoEncoder(codec: codec, width: content.width, height: content.height, fps: fps,
                                       bitrateMbps: mbps, lowLatencyRateControl: llrc)
        } catch {
            return "\(label): ✗ \(error.localizedDescription)"
        }
        let frames = OSAllocatedUnfairLock(initialState: [Frame]())
        let psnrs = OSAllocatedUnfairLock(initialState: [Double]())
        let cutAt = Int(seconds * Double(fps) / 2)
        let queue = DispatchQueue(label: "encoderlab", qos: .userInteractive)
        let indexOf = OSAllocatedUnfairLock(initialState: [UInt64: Int]())

        // Decoder for quality (every 6th frame measured; all frames decoded to keep references).
        var decoder: VTDecompressionSession?
        let gate = FrameGate()
        var scratch: [UInt8] = []
        let decodeQueue = DispatchQueue(label: "encoderlab.decode")
        encoder.onEncoded = { payload, keyframe, encodeNs, captureNs in
            let index = indexOf.withLock { $0[captureNs] } ?? -1
            frames.withLock { $0.append(Frame(bytes: payload.count, keyframe: keyframe, encodeMs: Double(encodeNs) / 1e6,
                                              index: index, afterCut: index >= cutAt)) }
            decodeQueue.async {
                guard case let .sample(sample, _, _) = gate.process(payload, lossBefore: false),
                      let f = CMSampleBufferGetFormatDescription(sample) else { return }
                if decoder == nil {
                    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                    VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil,
                                                 imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                                 decompressionSessionOut: &decoder)
                }
                guard let decoder else { return }
                VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                    guard status == noErr, let image, index >= 0, index % 6 == 0 else { return }
                    if let p = content.psnr(image, frame: index, scratch: &scratch) { psnrs.withLock { $0.append(p) } }
                }
            }
        }
        var pool: CVPixelBufferPool?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: content.width, kCVPixelBufferHeightKey: content.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let total = Int(seconds * Double(fps))
        var i = 0
        var cutOK = true
        let done = DispatchSemaphore(value: 0)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / fps), leeway: .microseconds(500))
        timer.setEventHandler {
            guard i < total else { timer.cancel(); done.signal(); return }
            if i > 0 && i % fps == 0 { encoder.requestKeyframe() }
            if i == cutAt { cutOK = encoder.setBitrate(mbps / 2) }
            if let pb = content.makeFrame(i, pool: pool!) {
                let ns = hostTimeNs()
                indexOf.withLock { $0[ns] = i }
                encoder.encode(pb, captureNs: ns)
            }
            i += 1
        }
        timer.resume()
        done.wait()
        Thread.sleep(forTimeInterval: 0.3)
        encoder.invalidate()
        decodeQueue.sync {}
        if let decoder { VTDecompressionSessionWaitForAsynchronousFrames(decoder); VTDecompressionSessionInvalidate(decoder) }

        let f = frames.withLock { $0 }
        let p = f.filter { !$0.keyframe }, k = f.filter { $0.keyframe }
        func stats(_ v: [Double]) -> (avg: Double, p95: Double, max: Double) {
            guard !v.isEmpty else { return (.nan, .nan, .nan) }
            let s = v.sorted()
            return (s.reduce(0, +) / Double(s.count), s[min(s.count - 1, s.count * 95 / 100)], s.last!)
        }
        let enc = stats(f.map(\.encodeMs))
        let kEnc = stats(k.map(\.encodeMs))
        let pSize = stats(p.map { Double($0.bytes) / 1024 })
        let kSize = stats(k.map { Double($0.bytes) / 1024 })
        // Achieved bitrate before the cut (skip the first second: start-up) and in the second after it.
        func mbpsOf(_ range: Range<Int>) -> Double {
            let b = f.filter { range.contains($0.index) }.reduce(0) { $0 + $1.bytes }
            return Double(b) * 8 / 1e6 / (Double(range.count) / Double(fps))
        }
        let before = mbpsOf(fps..<cutAt)
        let after1 = mbpsOf(cutAt..<(cutAt + fps / 4))
        let after2 = mbpsOf((cutAt + fps / 2)..<min(total, cutAt + fps))
        let q = psnrs.withLock { $0 }
        let qAvg = q.isEmpty ? Double.nan : q.reduce(0, +) / Double(q.count)
        // Worst single frame vs average P-frame: how bursty is the output for a paced link?
        let burst = pSize.max / max(pSize.avg, 0.001)
        return String(format: "%@ · %@ · out %d/%d · encode avg %.2f p95 %.2f max %.1f ms (keyframe %.1f) · P avg %.1f p95 %.1f max %.1f KB (max/avg %.1f×) · key avg %.0f max %.0f KB · %.1f Mbit/s → cut to %.0f: first 250 ms %.1f, 500-1000 ms %.1f%@ · PSNR %.1f dB (min %.1f)",
                      label as NSString, encoder.telemetry as NSString, f.count, total, enc.avg, enc.p95, enc.max, kEnc.avg,
                      pSize.avg, pSize.p95, pSize.max, burst, kSize.avg, kSize.max, before, mbps / 2, after1, after2,
                      (cutOK ? "" : " (setBitrate refused)") as NSString, qAvg, q.min() ?? .nan)
    }
}
