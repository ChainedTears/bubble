import CoreMedia
import Foundation
import VideoToolbox

/// Decodes frames in the order given, and says plainly when it can't.
/// Feed it from one queue; output arrives on VideoToolbox's thread, in order.
public final class VideoDecoder: @unchecked Sendable {
    private let output: @Sendable (CVPixelBuffer) -> Void
    private let failed: @Sendable () -> Void
    private let lock = NSLock()
    private var builder: SampleBuilder
    private var session: VTDecompressionSession?
    /// After a failure nothing decodes until the next keyframe.
    private var waiting = true
    /// Frames given to the current session that haven't come out, and since
    /// when it has been silent.
    private var outstanding = 0
    private var silentSince = DispatchTime.now()
    private var generation = 0
    /// Times the decoder accepted frames, returned nothing and was replaced.
    public private(set) var stalls = 0
    /// For tests: swallows output, as a stalled decoder does.
    var swallowing = false

    public init(codec: StreamRequest.Codec, output: @escaping @Sendable (CVPixelBuffer) -> Void, failed: @escaping @Sendable () -> Void) {
        builder = SampleBuilder(codec: codec); self.output = output; self.failed = failed
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    public func decode(_ frame: Data, keyframe: Bool) {
        if lock.withLock({ outstanding >= 8 && DispatchTime.now() > silentSince + .milliseconds(400) }) {
            stalls += 1
            drop()
            fail()
        }
        if lock.withLock({ waiting && !keyframe }) { return failed() }
        guard let sample = builder.sample(frame), let format = sample.formatDescription else { return fail() }
        if session.map({ !VTDecompressionSessionCanAcceptFormatDescription($0, formatDescription: format) }) ?? true {
            drop()
            let wanted: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
            ]
            VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                         imageBufferAttributes: wanted as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
            if let session { VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
        }
        guard let session else { return fail() }
        let mine = lock.withLock {
            waiting = false
            if outstanding == 0 { silentSince = .now() }
            outstanding += 1
            return generation
        }
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil
        ) { [weak self] status, _, image, _, _ in
            guard let self, lock.withLock({
                guard mine == generation, !swallowing else { return false } // from a replaced session
                outstanding -= 1
                silentSince = .now()
                return true
            }) else { return }
            if status == noErr, let image { output(image) } else { fail() }
        }
        if status != noErr {
            // iOS takes the decoder away in the background; start afresh.
            drop()
            fail()
        }
    }

    /// Waits until everything given so far has come out.
    public func finish() { if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) } }

    private func drop() {
        lock.withLock { generation += 1; outstanding = 0 }
        guard let old = session else { return }
        session = nil
        // Elsewhere, because closing a stalled session may never return.
        nonisolated(unsafe) let o = old
        DispatchQueue.global(qos: .utility).async { VTDecompressionSessionInvalidate(o) }
    }

    private func fail() { lock.withLock { waiting = true }; failed() }
}
