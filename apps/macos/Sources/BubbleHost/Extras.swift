import AppKit
import AVFoundation
import BubbleKit
import CoreAudio

/// The phone's microphone, played into BlackHole, a free virtual cable that
/// apps can then choose as their microphone. macOS offers no other way.
final class PhoneMicrophone: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let playout = PlayoutBuffer(channels: 1)
    private let decoder: OpusDecoder
    private let lock = NSLock()

    static var cable: AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { id in
            var name: Unmanaged<CFString>?, n = UInt32(MemoryLayout<CFString?>.size)
            var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &name) == noErr && (name?.takeRetainedValue() as String?)?.hasPrefix("BlackHole") == true
        }
    }

    init?() {
        guard var device = Self.cable, let d = OpusDecoder(channels: 1),
              let format = AVAudioFormat(standardFormatWithSampleRate: AudioWire.rate, channels: 1), let unit = engine.outputNode.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        else { return nil }
        decoder = d
        let playout = playout
        let source = AVAudioSourceNode(format: format) { _, _, frames, list in
            let b = UnsafeMutableAudioBufferListPointer(list)[0]
            playout.read(into: UnsafeMutableBufferPointer(start: b.mData!.assumingMemoryBound(to: Float.self), count: Int(frames)))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return nil }
    }

    func receive(_ opus: Data?) { lock.withLock { decoder.decode(opus) { playout.write($0) } } }
    func stop() { engine.stop() }
}

/// Reports what is copied on this Mac, leaving out passwords.
@MainActor
final class ClipboardWatcher {
    private var count = NSPasteboard.general.changeCount
    private var timer: Timer?

    init(_ copied: @escaping @MainActor (ControlMessage) -> Void) {
        timer = .scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let m = self?.changed() { copied(m) } }
        }
    }
    func stop() { timer?.invalidate() }

    private func changed() -> ControlMessage? {
        let p = NSPasteboard.general
        guard p.changeCount != count else { return nil }
        count = p.changeCount
        let kinds = Set((p.types ?? []).map(\.rawValue))
        guard kinds.isDisjoint(with: ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", NSPasteboard.PasteboardType.fileURL.rawValue]) else { return nil }
        if let t = p.string(forType: .string), !t.isEmpty { return .clipboard(text: t) }
        let png = p.data(forType: .png) ?? p.data(forType: .tiff).flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
        return png.flatMap { $0.count < 16 << 20 ? .clipboardImage(png: $0) : nil }
    }

    /// From the phone, so not reported back.
    func set(_ m: ControlMessage) {
        let p = NSPasteboard.general
        p.clearContents()
        switch m {
        case .clipboard(let t): p.setString(t, forType: .string)
        case .clipboardImage(let d): p.setData(d, forType: .png)
        default: break
        }
        count = p.changeCount
    }
}
