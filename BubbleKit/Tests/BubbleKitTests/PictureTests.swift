import CoreMedia
import Foundation
import Testing
import VideoToolbox
@testable import BubbleKit

/// Encode, convert to Annex B and back, and decode: every frame must survive.
@Suite(.serialized) struct PictureTests {
    @Test(arguments: [StreamRequest.Codec.hevc, .h264], [true, false])
    func everyFrameDecodes(codec: StreamRequest.Codec, lowLatency: Bool) throws {
        let w = 640, h = 480
        var enc: VTCompressionSession?
        VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: lowLatency] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
        let created = enc, e = try #require(created)
        VTSessionSetProperty(e, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(e, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let out = Box([Data]())
        for i in 0..<60 {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            let made = pb, image = try #require(made)
            CVPixelBufferLockBaseAddress(image, [])
            memset(CVPixelBufferGetBaseAddress(image)!, Int32(i * 4), CVPixelBufferGetBytesPerRow(image) * h)
            CVPixelBufferUnlockBaseAddress(image, [])
            VTCompressionSessionEncodeFrame(e, imageBuffer: image, presentationTimeStamp: CMTime(value: Int64(i), timescale: 60),
                                            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, s in
                if let s, let d = AnnexB.encode(s, keyframe: i == 0) { out.with { $0.append(d) } }
            }
            Thread.sleep(forTimeInterval: 0.004)
        }
        VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid)
        let frames = out.with { $0 }
        // Low-latency rate control may skip pictures, but only that.
        #expect(lowLatency ? frames.count > 10 : frames.count == 60)

        let shown = Box(0), failures = Box(0)
        let d = VideoDecoder(codec: codec, output: { _ in shown.with { $0 += 1 } }, failed: { failures.with { $0 += 1 } })
        d.decode(frames[1], keyframe: false) // can't start in the middle
        #expect(failures.with { $0 } == 1)
        for (i, f) in frames.enumerated() { d.decode(f, keyframe: i == 0) }
        d.finish()
        #expect(shown.with { $0 } == frames.count)
        #expect(failures.with { $0 } == 1)

        // A decoder that goes silent is replaced, and a keyframe starts it again.
        d.swallowing = true
        for f in frames.prefix(10).dropFirst() { d.decode(f, keyframe: false) }
        Thread.sleep(forTimeInterval: 0.5)
        #expect(d.stalls == 0)
        d.decode(frames[1], keyframe: false)
        #expect(d.stalls == 1)
        #expect(failures.with { $0 } >= 2)
        d.swallowing = false
        let before = shown.with { $0 }
        for (i, f) in frames.prefix(10).enumerated() { d.decode(f, keyframe: i == 0) }
        d.finish()
        #expect(shown.with { $0 } == before + 10)
        #expect(d.stalls == 1)
    }
}
