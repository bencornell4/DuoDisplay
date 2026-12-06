import Foundation
import VideoToolbox
import CoreMedia
import os

/// Hardware video encoder configured for minimum latency:
/// real-time mode, no B-frames, no frame delay, keyframes only on demand (ProRes: every frame).
///
/// Measured on an M4 (3024×1890): HEVC ≈ 7.7 ms/frame, H.264 ≈ 12.5 ms, H.264 with Apple's
/// "low-latency rate control" ≈ 15.5 ms. That mode only smooths frame sizes for slow links,
/// which Thunderbolt does not need, so it is off by default.
final class VideoEncoder {
    let codec: VideoCodec
    private(set) var lowLatencyMode = false
    private(set) var hardware = true
    /// What VideoToolbox actually picked (kVTCompressionPropertyKey_EncoderID), e.g.
    /// "com.apple.videotoolbox.videoencoder.ave.hevc"; nil if it does not say.
    private(set) var encoderID: String?
    /// Low-latency rate control was asked for but the encoder refused it (fell back to normal).
    private(set) var lowLatencyRefused = false
    private(set) var bitrateMbps: Double
    /// Frames VideoToolbox accepted but produced no output for (dropped, e.g. by data rate limits).
    let droppedFrames = OSAllocatedUnfairLock(initialState: 0)
    private var session: VTCompressionSession?
    private var forceKeyframeNext = true   // touched only on the capture queue

    /// (payload, isKeyframe, encode duration in ns, captureNs of the frame) — called on VideoToolbox'
    /// output thread, in order.
    var onEncoded: ((Data, Bool, UInt64, UInt64) -> Void)?

    init(codec: VideoCodec, width: Int, height: Int, fps: Int, bitrateMbps: Double,
         lowLatencyRateControl: Bool = ProcessInfo.processInfo.environment["DD_LLRC"] != nil) throws {
        self.codec = codec
        self.bitrateMbps = bitrateMbps
        var created: VTCompressionSession?
        var status: OSStatus = -1
        for lowLatency in (lowLatencyRateControl && !codec.isIntraOnly ? [true, false] : [false]) {
            var spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            created = nil
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: codec.cmCodecType, encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
            if status == noErr, created != nil { lowLatencyMode = lowLatency; break }
        }
        lowLatencyRefused = lowLatencyRateControl && !codec.isIntraOnly && !lowLatencyMode
        guard status == noErr, let session = created else {
            throw DDError("Could not create video encoder (\(codec.label) \(width)×\(height)): \(status)")
        }
        self.session = session

        func set(_ key: CFString, _ value: CFTypeRef) { VTSessionSetProperty(session, key: key, value: value) }
        let bitrate = Int(bitrateMbps * 1_000_000)
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // ProRes: fixed quality per frame, every frame a keyframe – no profile, bitrate or GOP to set.
        if !codec.isIntraOnly {
            set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
            set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0))
            set(kVTCompressionPropertyKey_ProfileLevel,
                codec == .h264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
            if codec == .h264 { set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC) }
            set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
            set(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: Double(bitrate) / 8 * 1.5), NSNumber(value: 1.0)] as CFArray)
            set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 3600))
            set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 3600))
        }
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
        var usingHardware: CFTypeRef?
        if VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                 allocator: nil, valueOut: &usingHardware) == noErr,
           let flag = usingHardware as? Bool {
            hardware = flag
        }
        var id: CFTypeRef?
        if VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_EncoderID, allocator: nil, valueOut: &id) == noErr {
            encoderID = id as? String
        }
    }

    /// One line for logs and the stream details: codec, encoder, rate control.
    var telemetry: String {
        var s = "\(codec.label) \(hardware ? "hardware" : "SOFTWARE") encoder"
        if let encoderID { s += " \(encoderID.replacingOccurrences(of: "com.apple.videotoolbox.videoencoder.", with: ""))" }
        if lowLatencyMode { s += ", low-latency rate control" }
        if lowLatencyRefused { s += ", low-latency rate control refused" }
        return s
    }

    /// Changes the target bitrate of the running encoder (call on the capture queue).
    /// No-op for intra-only codecs. Returns false if VideoToolbox rejected it.
    @discardableResult
    func setBitrate(_ mbps: Double) -> Bool {
        guard let session, !codec.isIntraOnly else { return false }
        let bitrate = Int(mbps * 1_000_000)
        let a = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        let b = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                     value: [NSNumber(value: Double(bitrate) / 8 * 1.5), NSNumber(value: 1.0)] as CFArray)
        if a == noErr { bitrateMbps = mbps }
        return a == noErr && b == noErr
    }

    deinit { invalidate() }

    func invalidate() {
        guard let session else { return }
        self.session = nil
        VTCompressionSessionInvalidate(session)
    }

    /// Call on the capture queue. `minQP`: make this keyframe coarse (and small) by raising the
    /// encoder's minimum frame QP for it alone – the following P-frames sharpen the picture again.
    /// For recovery keyframes on slow links: a full-quality keyframe is 25–60 P-frames' worth.
    func requestKeyframe(minQP: Int? = nil) {
        forceKeyframeNext = true
        keyframeMinQP = minQP
    }
    private var keyframeMinQP: Int?
    private var minQPRaised = false
    /// The session's own minimum QP before we raised it (restored after the keyframe).
    private lazy var defaultMinQP: NSNumber? = {
        guard let session else { return nil }
        var v: CFTypeRef?
        return VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, allocator: nil, valueOut: &v) == noErr
            ? v as? NSNumber : nil
    }()

    /// Probes long-term reference support (keyframe-free loss recovery): enables LTR and reports
    /// whether VideoToolbox accepted it. Before the first frame only.
    func enableLTR() -> Bool {
        guard let session else { return false }
        return VTSessionSetProperty(session, key: kVTCompressionPropertyKey_EnableLTR, value: kCFBooleanTrue) == noErr
    }
    /// Frames carrying an LTR acknowledgement token so far (only with enableLTR()).
    let ltrTokens = OSAllocatedUnfairLock(initialState: 0)

    /// Called on VideoToolbox' output thread after every submitted frame (encoded or dropped).
    var onFrameDone: (() -> Void)?

    /// Call on the capture queue. Returns false if the frame was not accepted (no callback follows).
    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer, captureNs: UInt64) -> Bool {
        guard let session else { return false }
        var properties: CFDictionary?
        if minQPRaised {
            minQPRaised = false
            // The default is -1 ("not set"), but writing -1 back mid-stream left the raised limit in
            // force (measured: quality stayed at the keyframe's level). An explicit 1 = no real limit.
            let restore = (defaultMinQP?.intValue ?? -1) > 0 ? defaultMinQP! : NSNumber(value: 1)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: restore)
        }
        if forceKeyframeNext {
            forceKeyframeNext = false
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            if let qp = keyframeMinQP {
                keyframeMinQP = nil
                _ = defaultMinQP
                minQPRaised = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP,
                                                   value: NSNumber(value: qp)) == noErr
            }
        }
        let submitted = hostTimeNs()
        let pts = CMTime(value: CMTimeValue(submitted), timescale: 1_000_000_000)
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            if status == noErr, let sampleBuffer {
                self.emit(sampleBuffer, captureNs: captureNs, encodeNs: hostTimeNs() &- submitted)
            } else {
                self.droppedFrames.withLock { $0 += 1 }
            }
            self.onFrameDone?()
        }
        if status != noErr {
            forceKeyframeNext = true
            return false
        }
        return true
    }

    private func emit(_ sampleBuffer: CMSampleBuffer, captureNs: UInt64, encodeNs: UInt64) {
        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[String: Any]] {
            if let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool { keyframe = !notSync }
            if attachments.first?[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken as String] != nil {
                ltrTokens.withLock { $0 += 1 }
            }
        }
        var parameterSets: [Data] = []
        if keyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            parameterSets = FrameCodec.parameterSets(of: format, codec: codec)
        }
        guard let data = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let payload = FrameCodec.buildPayload(codec: codec, keyframe: keyframe, captureNs: captureNs,
                                              parameterSets: parameterSets, sampleData: data)
        onEncoded?(payload, keyframe, encodeNs, captureNs)
    }
}
