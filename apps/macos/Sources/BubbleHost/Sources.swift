import BubbleKit
import CoreGraphics
import CoreText
import CoreVideo
import ScreenCaptureKit
import VirtualDisplay

/// Something that produces pictures for a phone.
protocol PictureSource: AnyObject, Sendable {
    /// Logical size in points, and pixels per point, actually in use.
    var geometry: (size: CGSize, scale: Double) { get }
    /// The display that input goes to, or nil when input is only logged.
    var display: CGDirectDisplayID? { get }
    /// Gets the computer's sound, interleaved stereo at 48 kHz.
    var onSound: (@Sendable (UnsafeBufferPointer<Float>) -> Void)? { get set }
    func requestKeyframe()
    /// Whether the pointer is part of the picture.
    func showPointer(_ on: Bool)
    func stop() async
}

/// A callback that can be changed while another thread uses it.
final class SoundTap: @unchecked Sendable {
    private let lock = NSLock()
    private var f: (@Sendable (UnsafeBufferPointer<Float>) -> Void)?
    var value: (@Sendable (UnsafeBufferPointer<Float>) -> Void)? {
        get { lock.withLock { f } }
        set { lock.withLock { f = newValue } }
    }
}

enum SourceError: LocalizedError {
    case noVirtualDisplay, displayMissing, encoder
    var errorDescription: String? {
        switch self {
        case .noVirtualDisplay: "This version of macOS wouldn't create a display for the phone."
        case .displayMissing: "The phone's display didn't appear."
        case .encoder: "The video encoder didn't start."
        }
    }
}

/// The virtual display that stands in for the phone. While it exists, the
/// Mac's own screens mirror it, so every window is reachable from the phone.
/// macOS undoes the arrangement by itself if this app quits or crashes.
@MainActor
final class PhoneDisplay {
    private let display: CGVirtualDisplay
    private(set) var size = CGSize.zero
    private(set) var scale = 1.0
    var id: CGDirectDisplayID { display.displayID }

    private let mirroring: Bool

    init(mirroring: Bool = true) throws {
        self.mirroring = mirroring
        guard let d = BubbleCreateDisplay("Bubble", 7680, 7680) else { throw SourceError.noVirtualDisplay }
        display = d
    }

    func resize(for r: StreamRequest) async throws {
        // macOS draws at 1x or 2x; anything from 1.5 up is drawn at 2x.
        let hiDPI = r.scale >= 1.5
        let w = (Double(r.width) / r.scale).rounded(), h = (Double(r.height) / r.scale).rounded()
        // Resized while mirrored, a monitor is left at 800x600 with no usable
        // picture, so it is let go first and attached again at the new size.
        if mirroring, size != CGSize(width: w, height: h) { mirror(false) }
        guard BubbleSetDisplayMode(display, UInt32(w), UInt32(h), hiDPI, Double(r.frameRate)) else { throw SourceError.noVirtualDisplay }
        size = CGSize(width: w, height: h)
        scale = hiDPI ? 2 : 1
        // macOS offers the exact mode among others, but doesn't pick it itself.
        for _ in 0..<150 {
            if selectMode() { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard selectMode() else { throw SourceError.displayMissing }
        if mirroring { mirror(true) }
    }

    /// True once the display is running at exactly the size asked for.
    private func selectMode() -> Bool {
        let w = Int(size.width), h = Int(size.height), px = Int(size.width * scale)
        func right(_ m: CGDisplayMode) -> Bool { m.width == w && m.height == h && m.pixelWidth == px }
        if let now = CGDisplayCopyDisplayMode(id), right(now) { return CGDisplayBounds(id).size == size }
        let all = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]
        var config: CGDisplayConfigRef?
        guard let mode = all?.filter(right).max(by: { $0.refreshRate < $1.refreshRate }),
              CGBeginDisplayConfiguration(&config) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        CGCompleteDisplayConfiguration(config, .forAppOnly)
        return false // checked again on the next round
    }

    private func mirror(_ on: Bool) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let others = ids.prefix(Int(n)).filter { $0 != id && (CGDisplayMirrorsDisplay($0) == id) != on }
        var config: CGDisplayConfigRef?
        guard !others.isEmpty, CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        for o in others { CGConfigureDisplayMirrorOfDisplay(config, o, on ? id : kCGNullDirectDisplay) }
        CGCompleteDisplayConfiguration(config, .forAppOnly)
    }
}

final class ScreenSource: NSObject, PictureSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let geometry: (size: CGSize, scale: Double)
    let display: CGDirectDisplayID?
    private let encoder: VideoEncoder
    private let sound = SoundTap()
    var onSound: (@Sendable (UnsafeBufferPointer<Float>) -> Void)? { get { sound.value } set { sound.value = newValue } }
    private let soundQueue = DispatchQueue(label: "bubble.sound", qos: .userInteractive)
    private let stream: SCStream
    private let configuration = SCStreamConfiguration()
    private let queue = DispatchQueue(label: "bubble.capture", qos: .userInteractive)
    private let failed: @Sendable (String) -> Void
    private var last: CVPixelBuffer?
    private var stopped = false

    @MainActor
    static func start(on phone: PhoneDisplay, _ r: StreamRequest, output: @escaping VideoEncoder.Output, failed: @escaping @Sendable (String) -> Void) async throws -> ScreenSource {
        try await phone.resize(for: r)
        var found: SCDisplay?
        for _ in 0..<20 where found == nil {
            found = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false).displays.first { $0.displayID == phone.id }
            if found == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        guard let found else { throw SourceError.displayMissing }
        let s = try ScreenSource(found, phone.size, phone.scale, r, output, failed)
        try await s.stream.startCapture()
        return s
    }

    private init(_ d: SCDisplay, _ size: CGSize, _ scale: Double, _ r: StreamRequest, _ output: @escaping VideoEncoder.Output, _ failed: @escaping @Sendable (String) -> Void) throws {
        guard let e = VideoEncoder(width: r.width, height: r.height, request: r, output: output) else { throw SourceError.encoder }
        encoder = e
        geometry = (size, scale)
        display = d.displayID
        self.failed = failed
        let c = configuration
        c.width = r.width
        c.height = r.height
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(r.frameRate))
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.showsCursor = false // the phone draws it
        c.queueDepth = 4
        c.capturesAudio = true
        c.excludesCurrentProcessAudio = true // the phone's own microphone
        c.sampleRate = Int(AudioWire.rate)
        c.channelCount = 2
        stream = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: c, delegate: nil)
        super.init()
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: soundQueue)
    }

    func showPointer(_ on: Bool) {
        guard configuration.showsCursor != on else { return }
        configuration.showsCursor = on
        stream.updateConfiguration(configuration) { _ in }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { return heard(b) }
        guard type == .screen, let image = b.imageBuffer else { return } // no image means nothing changed
        last = image
        encoder.encode(image, at: b.presentationTimeStamp)
    }

    private func heard(_ b: CMSampleBuffer) {
        guard let onSound, let format = b.formatDescription?.audioStreamBasicDescription, format.mBitsPerChannel == 32 else { return }
        try? b.withAudioBufferList { list, _ in
            let channels = list.compactMap { $0.mData?.assumingMemoryBound(to: Float.self) }
            guard let first = channels.first else { return }
            if list[0].mNumberChannels == 2 { return onSound(UnsafeBufferPointer(start: first, count: b.numSamples * 2)) }
            let second = channels.count > 1 ? channels[1] : first
            let both = (0..<b.numSamples * 2).map { $0 & 1 == 0 ? first[$0 / 2] : second[$0 / 2] }
            both.withUnsafeBufferPointer(onSound)
        }
    }

    /// A still screen produces no frames, so a keyframe re-sends the last one.
    func requestKeyframe() {
        encoder.requestKeyframe()
        queue.asyncAfter(deadline: .now() + 0.02) { [self] in
            if let last, !stopped { encoder.encode(last, at: CMClock.hostTimeClock.time) }
        }
    }

    func stop() async {
        queue.sync { stopped = true; last = nil }
        try? await stream.stopCapture()
    }
}

/// A moving picture that needs no permissions and touches no display.
final class DemoSource: PictureSource, @unchecked Sendable {
    let geometry: (size: CGSize, scale: Double)
    let display: CGDirectDisplayID? = nil
    private let encoder: VideoEncoder
    private let sound = SoundTap()
    var onSound: (@Sendable (UnsafeBufferPointer<Float>) -> Void)? { get { sound.value } set { sound.value = newValue } }
    private var soundAt = 0
    func showPointer(_ on: Bool) {}
    private let queue = DispatchQueue(label: "bubble.demo", qos: .userInteractive)
    private let timer: DispatchSourceTimer
    private var pool: CVPixelBufferPool?
    private var tick = 0

    init(_ r: StreamRequest, output: @escaping VideoEncoder.Output) throws {
        guard let e = VideoEncoder(width: r.width, height: r.height, request: r, output: output) else { throw SourceError.encoder }
        encoder = e
        geometry = (CGSize(width: Double(r.width) / r.scale, height: Double(r.height) / r.scale), r.scale)
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: r.width,
            kCVPixelBufferHeightKey: r.height, kCVPixelBufferIOSurfacePropertiesKey: [:],
        ] as CFDictionary, &pool)
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: 1 / Double(min(r.frameRate, 60)), leeway: .microseconds(200))
        timer.setEventHandler { [weak self] in self?.draw(r) }
        timer.resume()
    }

    /// A tone too quiet to hear, kept in time with the clock.
    private func hum() {
        let now = Int(ProcessInfo.processInfo.systemUptime * AudioWire.rate)
        if soundAt == 0 || now - soundAt > 48000 { soundAt = now }
        let tone = (soundAt * 2..<now * 2).map { 0.0005 * sin(Float($0 / 2 % 48000) * 2 * .pi * 440 / 48000) }
        soundAt = now
        if let onSound { tone.withUnsafeBufferPointer(onSound) }
    }

    private func draw(_ r: StreamRequest) {
        hum()
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let image = made else { return }
        CVPixelBufferLockBaseAddress(image, [])
        if let g = CGContext(data: CVPixelBufferGetBaseAddress(image), width: r.width, height: r.height, bitsPerComponent: 8,
                             bytesPerRow: CVPixelBufferGetBytesPerRow(image), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            let w = Double(r.width), h = Double(r.height), t = Double(tick)
            g.setFillColor(CGColor(red: 0.98, green: 0.976, blue: 0.96, alpha: 1)); g.fill([CGRect(x: 0, y: 0, width: w, height: h)])
            // A border one pixel in proves that nothing is cropped.
            g.setStrokeColor(CGColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1)); g.setLineWidth(4)
            g.stroke(CGRect(x: 2, y: 2, width: w - 4, height: h - 4))
            g.setFillColor(CGColor(red: 0.97, green: 0.81, blue: 0.34, alpha: 1))
            let d = w * 0.18
            g.fillEllipse(in: CGRect(x: (w - d) * (0.5 + 0.5 * sin(t / 50)), y: (h - d) * (0.5 + 0.4 * cos(t / 37)), width: d, height: d))
            let font = CTFontCreateWithName("Menlo" as CFString, w / 16, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: "\(r.width)x\(r.height) #\(tick)", attributes: [.init(kCTFontAttributeName as String): font]))
            g.textPosition = CGPoint(x: w * 0.08, y: h * 0.85)
            CTLineDraw(line, g)
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        tick += 1
        encoder.encode(image, at: CMClock.hostTimeClock.time)
    }

    func requestKeyframe() { encoder.requestKeyframe() }
    func stop() async { timer.cancel(); queue.sync {} }
}
