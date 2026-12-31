import CoreMedia
import Foundation
import VideoToolbox

/// Hardware encoding tuned for delay: no reordering, one frame in and one out,
/// keyframes only when asked for.
public final class VideoEncoder: @unchecked Sendable {
    public typealias Output = @Sendable (_ data: Data, _ keyframe: Bool, _ captureMs: UInt32) -> Void
    private let session: VTCompressionSession
    private let output: Output
    private let lock = NSLock()
    private var wantKeyframe = true

    public init?(width: Int, height: Int, request r: StreamRequest, output: @escaping Output) {
        let codec = r.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var made: VTCompressionSession?
        // Not EnableLowLatencyRateControl: on this M2 at 2852x2006 it took 109 ms
        // from screen to encoded frame, against 9 ms without it.
        VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: codec,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard let made else { return nil }
        session = made
        self.output = output
        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(session, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1 << 20)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, r.frameRate)
        set(kVTCompressionPropertyKey_AverageBitRate, r.bitrate)
        set(kVTCompressionPropertyKey_ProfileLevel, r.codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { VTCompressionSessionInvalidate(session) }

    public func requestKeyframe() { lock.withLock { wantKeyframe = true } }

    public func encode(_ image: CVPixelBuffer, at time: CMTime) {
        let key = lock.withLock { defer { wantKeyframe = false }; return wantKeyframe }
        let ms = UInt32(truncatingIfNeeded: Int64(time.seconds * 1000))
        let output = output
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: image, presentationTimeStamp: time, duration: .invalid,
            frameProperties: key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard status == noErr, let sample else {
                // Skipping a picture to hold the bitrate is allowed, and later
                // pictures don't depend on it; only a lost keyframe matters.
                if key || status != noErr { self?.requestKeyframe() }
                return
            }
            let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
            let isKey = info?[kCMSampleAttachmentKey_NotSync] as? Bool != true
            if let data = AnnexB.encode(sample, keyframe: isKey) { output(data, isKey, ms) }
        }
    }
}
