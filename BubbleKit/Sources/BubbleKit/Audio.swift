import AVFoundation
import Foundation

/// Sound travels as Opus, 10 ms at a time, at 48 kHz.
public enum AudioWire {
    public static let rate = 48000.0
    public static let frame = 480
}

struct AudioSender {
    private var before = Data(), sequence: UInt32 = 0
    mutating func packet(_ opus: Data) -> Data {
        defer { before = opus; sequence &+= 1 }
        return MediaPayload.audio(opus, before: before, sequence: sequence)
    }
}

/// Puts frames in order. A frame lost on its own comes from the next packet;
/// after a longer gap nil stands for each one missing.
struct AudioOrder {
    static let longest: UInt32 = 10
    private var next: UInt32?

    mutating func receive(_ payload: Data) -> [Data?] {
        guard let p = MediaPayload.readAudio(payload) else { return [] }
        defer { if next == nil || p.sequence >= next! { next = p.sequence &+ 1 } }
        guard let next else { return [p.now] }
        guard p.sequence >= next else { return [] }
        let missed = p.sequence - next
        if missed == 0 { return [p.now] }
        if missed > Self.longest { return [p.now] } // start afresh
        return [Data?](repeating: nil, count: Int(missed) - 1) + [p.before.isEmpty ? nil : p.before, p.now]
    }
}

/// Holds just enough sound to cover the network's unevenness. One thread
/// writes, another reads; interleaved samples.
public final class PlayoutBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let channels: Int
    private var samples: [Float] = []
    private var read = 0
    private var playing = false
    /// In frames; grows after a dropout, and shrinks slowly when all is well.
    private var target: Int
    private let least: Int
    private var smooth = 0
    private var ranDryAt = 0.0

    public init(channels: Int, milliseconds: Int = 30) {
        self.channels = channels
        least = milliseconds * 48
        target = least
    }

    private var held: Int { (samples.count - read) / channels }
    public var milliseconds: Int { lock.withLock { held / 48 } }

    public func write(_ new: UnsafeBufferPointer<Float>) {
        lock.withLock {
            // Sound resuming soon after running dry was a hiccup, not silence.
            if !playing, held == 0, ranDryAt > 0, ProcessInfo.processInfo.systemUptime - ranDryAt < 0.2 { target = min(target + 480, 5760); ranDryAt = 0 }
            samples.append(contentsOf: new)
            if held > target + 3840 { read += (held - target) * channels }
            if read > 48000 { samples.removeFirst(read); read = 0 }
        }
    }

    /// Always fills `out`, with silence where there is nothing to play.
    public func read(into out: UnsafeMutableBufferPointer<Float>) {
        lock.withLock {
            let want = out.count / channels
            if !playing, held >= target { playing = true }
            guard playing else { return out.update(repeating: 0) }
            let n = min(want, held) * channels
            for i in 0..<n { out[i] = samples[read + i] }
            for i in n..<out.count { out[i] = 0 }
            read += n
            smooth += want
            if held == 0, n < out.count { playing = false; smooth = 0; ranDryAt = ProcessInfo.processInfo.systemUptime }
            if smooth > 48000 * 20 { smooth = 0; target = max(least, target - 240) }
        }
    }
}

public final class OpusEncoder {
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioCompressedBuffer
    private let channels: Int
    private var waiting: [Float] = []

    public init?(channels: Int, bitrate: Int) {
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioWire.rate, channels: AVAudioChannelCount(channels), interleaved: true),
              let opus = Self.format(channels), let c = AVAudioConverter(from: pcm, to: opus),
              let i = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(AudioWire.frame)) else { return nil }
        c.bitRate = bitrate
        converter = c; input = i; self.channels = channels
        output = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: max(c.maximumOutputPacketSize, 1500))
    }

    static func format(_ channels: Int) -> AVAudioFormat? {
        var d = AudioStreamBasicDescription(mSampleRate: AudioWire.rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: UInt32(AudioWire.frame), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)
    }

    /// Takes any amount of interleaved sound and returns the frames now complete.
    public func encode(_ new: UnsafeBufferPointer<Float>) -> [Data] {
        waiting.append(contentsOf: new)
        let n = AudioWire.frame * channels
        var out: [Data] = []
        while waiting.count >= n {
            waiting.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
            input.frameLength = AVAudioFrameCount(AudioWire.frame)
            waiting.removeFirst(n)
            var given = false, error: NSError?
            let status = converter.convert(to: output, error: &error) { [input] _, s in
                if given { s.pointee = .noDataNow; return nil }
                given = true
                s.pointee = .haveData
                return input
            }
            if status != .error, output.packetCount > 0, output.byteLength > 0 { out.append(Data(bytes: output.data, count: Int(output.byteLength))) }
        }
        return out
    }
}

public final class OpusDecoder {
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer
    private let output: AVAudioPCMBuffer
    private let channels: Int

    public init?(channels: Int) {
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioWire.rate, channels: AVAudioChannelCount(channels), interleaved: true),
              let opus = OpusEncoder.format(channels), let c = AVAudioConverter(from: opus, to: pcm),
              let o = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760) else { return nil }
        converter = c; output = o; self.channels = channels
        input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: 1500)
    }

    /// Hands decoded samples to `use`; a lost frame becomes silence.
    public func decode(_ opus: Data?, _ use: (UnsafeBufferPointer<Float>) -> Void) {
        guard let opus, !opus.isEmpty, opus.count <= 1500 else {
            return [Float](repeating: 0, count: AudioWire.frame * channels).withUnsafeBufferPointer(use)
        }
        opus.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: opus.count)
        input.byteLength = UInt32(opus.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(opus.count))
        var given = false, error: NSError?
        output.frameLength = 0
        let status = converter.convert(to: output, error: &error) { [input] _, s in
            if given { s.pointee = .noDataNow; return nil }
            given = true
            s.pointee = .haveData
            return input
        }
        if status != .error, output.frameLength > 0 { use(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength) * channels)) }
    }
}
