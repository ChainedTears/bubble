import AVFoundation
import BubbleKit
import CoreMediaIO
import VideoToolbox

/// The phone's camera, shown through OBS's virtual camera, which apps can then
/// choose. macOS lets only specially approved apps add a camera; OBS is one,
/// and its camera takes pictures from other apps too. OBS needn't be open.
final class VirtualCamera: @unchecked Sendable {
    private let device: CMIOObjectID, stream: CMIOStreamID
    private let queue: CMSimpleQueue
    private let format: CMFormatDescription
    private let work = DispatchQueue(label: "camera", qos: .userInteractive)
    private let transfer: VTPixelTransferSession
    private var pool: CVPixelBufferPool?
    private var assembler = VideoAssembler.camera
    private var decoder: VideoDecoder?
    private var asked = 0.0
    private let keyframe: @Sendable () -> Void
    private let count = Counter()

    private static func ids(_ object: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector), mScope: .init(kCMIOObjectPropertyScopeWildcard), mElement: .init(kCMIOObjectPropertyElementWildcard))
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        return CMIOObjectGetPropertyData(object, &a, 0, nil, size, &used, &out) == noErr ? out : []
    }
    private static func value<T>(_ object: CMIOObjectID, _ selector: Int, _ start: T) -> T? {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector), mScope: .init(kCMIOObjectPropertyScopeWildcard), mElement: .init(kCMIOObjectPropertyElementWildcard))
        var v = start, used: UInt32 = 0
        return CMIOObjectGetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), &used, &v) == noErr ? v : nil
    }

    static var installed: CMIOObjectID? {
        ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).first {
            let name: Unmanaged<CFString>?? = value($0, kCMIOObjectPropertyName, nil as Unmanaged<CFString>?)
            return (name ?? nil)?.takeRetainedValue() as String? == "OBS Virtual Camera"
        }
    }

    /// `keyframe` is called, not too often, when one is needed.
    init?(keyframe: @escaping @Sendable () -> Void) {
        guard let d = Self.installed,
              // Direction 0 carries pictures into the camera.
              let s = Self.ids(d, kCMIODevicePropertyStreams).first(where: { Self.value($0, kCMIOStreamPropertyDirection, UInt32(1)) == 0 }),
              let f = (Self.value(s, kCMIOStreamPropertyFormatDescription, nil as Unmanaged<CMFormatDescription>?) ?? nil)?.takeRetainedValue() else { return nil }
        var q: Unmanaged<CMSimpleQueue>?
        guard CMIOStreamCopyBufferQueue(s, { _, _, _ in }, nil, &q) == noErr, let q = q?.takeRetainedValue(),
              CMIODeviceStartStream(d, s) == noErr else { return nil }
        var t: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
        guard let t else { return nil }
        device = d; stream = s; format = f; queue = q; transfer = t; self.keyframe = keyframe
        VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
        let size = CMVideoFormatDescriptionGetDimensions(f)
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: CMFormatDescriptionGetMediaSubType(f), kCVPixelBufferWidthKey: size.width,
                                           kCVPixelBufferHeightKey: size.height, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)
        decoder = VideoDecoder(codec: .h264, output: { [weak self] in self?.show($0) }, failed: { keyframe() })
    }

    func receive(_ packet: Data) {
        work.async { [self] in
            for f in assembler.receive(packet) { decoder?.decode(f.data, keyframe: f.keyframe) }
            let now = ProcessInfo.processInfo.systemUptime
            if assembler.needsKeyframe, now - asked > 0.25 { asked = now; keyframe() }
        }
    }

    private func show(_ picture: CVPixelBuffer) {
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out,
              VTPixelTransferSessionTransferImage(transfer, from: picture, to: out) == noErr,
              CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var f: CMFormatDescription?, sample: CMSampleBuffer?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: out, formatDescriptionOut: &f)
        guard let f, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: out, formatDescription: f, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sample).toOpaque())
        _ = count.next()
    }

    func stop() { CMIODeviceStopStream(device, stream) }
}
