import AVFoundation

/// Decodes and shows frames without passing through the main thread.
public final class FrameSink: @unchecked Sendable {
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    /// Its own queue, so that slow decoding never holds up the pointer.
    private let queue = DispatchQueue(label: "bubble.decode", qos: .userInteractive)
    private var codec = StreamRequest.Codec.hevc
    private var decoder: VideoDecoder?
    private var shown = 0
    private var _onFailure: @Sendable () -> Void = {}
    public var onFailure: @Sendable () -> Void {
        get { lock.withLock { _onFailure } }
        set { lock.withLock { _onFailure = newValue } }
    }
    /// Frames decoded and handed to the display.
    public var count: Int { lock.withLock { shown } }

    public init(_ r: AVSampleBufferVideoRenderer) { renderer = r }

    public func reset(codec c: StreamRequest.Codec) {
        let d = VideoDecoder(codec: c, output: { [weak self] in self?.show($0) }, failed: { [weak self] in self?.onFailure() })
        lock.withLock { codec = c; decoder = d }
    }
    public func expect(codec c: StreamRequest.Codec) { if lock.withLock({ codec != c }) { reset(codec: c); onFailure() } }

    public func receive(_ f: VideoFrame) { queue.async { [self] in lock.withLock { decoder }?.decode(f.data, keyframe: f.keyframe) } }
    public var stalls: Int { lock.withLock { decoder }?.stalls ?? 0 }

    private func show(_ image: CVPixelBuffer) {
        guard let format = try? CMVideoFormatDescription(imageBuffer: image),
              let sample = try? CMSampleBuffer(imageBuffer: image, formatDescription: format, sampleTiming: CMSampleTimingInfo(
                duration: .invalid, presentationTimeStamp: CMClock.hostTimeClock.time, decodeTimeStamp: .invalid)) else { return }
        if let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            all.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        // Whole pictures, so anything still queued can go: only the newest matters.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding || !renderer.isReadyForMoreMediaData { renderer.flush() }
        renderer.enqueue(sample)
        lock.withLock { shown += 1 }
    }
}
