import AVFoundation

/// Plays the computer's sound and picks up the microphone. Everything that
/// touches the engine happens on one queue, since starting it can take a while.
public final class SessionAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "bubble.audio", qos: .userInitiated)
    private let playout = PlayoutBuffer(channels: 2)
    private let decoding = NSLock()
    private let decoder = OpusDecoder(channels: 2)
    private let send: @Sendable (Data) -> Void
    private var engine: AVAudioEngine?
    private var wanted = (sound: false, microphone: false)
    private var observers: [any NSObjectProtocol] = []
    private var frames = 0, picked = 0
    /// Echo cancelling is best, but where it stays silent plain recording is used.
    private var plain = false
    private var tries = 0
    /// Frames of sound received, and of microphone sent; for the tests.
    public var counts: (heard: Int, sent: Int) { decoding.withLock { (frames, picked) } }

    /// `send` gets the microphone as Opus.
    public init(send: @escaping @Sendable (Data) -> Void) {
        self.send = send
        let n = NotificationCenter.default
        // Headphones coming or going, and calls ending, need a fresh start.
        observers.append(n.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            let changed = note.object as AnyObject?
            nonisolated(unsafe) let c = changed
            self?.queue.async { [weak self] in if let self, let engine, c === engine { rebuild() } }
        })
        #if os(iOS)
        observers.append(n.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue else { return }
            self?.queue.async { [weak self] in self?.rebuild() }
        })
        #endif
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    public func set(sound: Bool, microphone: Bool) {
        queue.async { [self] in
            guard wanted != (sound, microphone) else { return }
            wanted = (sound, microphone)
            rebuild()
        }
    }
    public func stop() { set(sound: false, microphone: false) }

    /// One Opus frame of the computer's sound, nil if it was lost.
    public func receive(_ opus: Data?) {
        decoding.withLock {
            frames += 1
            decoder?.decode(opus) { playout.write($0) }
        }
    }

    private func rebuild() {
        engine?.stop()
        engine = nil
        guard wanted.sound || wanted.microphone else {
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            return
        }
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            if wanted.microphone {
                // Voice chat takes the computer's own sound out of the microphone.
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
            } else {
                try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
            }
            try? session.setPreferredSampleRate(AudioWire.rate)
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            #endif
            let e = AVAudioEngine()
            if wanted.microphone { try listen(e) }
            let playout = playout, format = AVAudioFormat(standardFormatWithSampleRate: AudioWire.rate, channels: 2)!
            let scratch = UnsafeMutableBufferPointer<Float>.allocate(capacity: 16384)
            scratch.initialize(repeating: 0)
            let source = AVAudioSourceNode(format: format) { _, _, n, list in
                let b = UnsafeMutableAudioBufferListPointer(list), n = min(Int(n), 8192)
                let both = UnsafeMutableBufferPointer(rebasing: scratch[..<(n * 2)])
                playout.read(into: both)
                for (c, buffer) in b.enumerated() {
                    guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for i in 0..<n { out[i] = both[i * 2 + min(c, 1)] }
                }
                return noErr
            }
            e.attach(source)
            e.connect(source, to: e.mainMixerNode, format: format)
            #if targetEnvironment(simulator)
            e.mainMixerNode.outputVolume = 0 // tests shouldn't be heard in the room
            #endif
            try e.start()
            engine = e
            if wanted.microphone { check() }
        } catch {
            NSLog("audio: \(error)")
            if wanted.microphone, !plain { plain = true; rebuild() }
        }
    }

    /// Makes sure that something is really being picked up.
    private func check() {
        let before = counts.sent
        tries += 1
        let mine = tries
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, mine == tries, wanted.microphone, !plain, counts.sent == before else { return }
            NSLog("audio: nothing from the microphone, trying plainly")
            plain = true
            rebuild()
        }
    }

    #if targetEnvironment(simulator)
    /// A tone, on Macs without a microphone.
    private func pretend() {
        let mine = tries + 1, encoder = OpusEncoder(channels: 1, bitrate: 48_000)
        nonisolated(unsafe) let e = encoder
        let start = DispatchTime.now()
        @Sendable func next(_ n: Int) {
            guard mine >= tries, wanted.microphone else { return }
            let tone = (0..<480).map { 0.2 * sin(Float((n * 480 + $0) % 48000) * 2 * .pi * 440 / 48000) }
            tone.withUnsafeBufferPointer { for f in e?.encode($0) ?? [] { send(f); sent() } }
            queue.asyncAfter(deadline: start + .milliseconds(10 * (n + 1)), qos: .userInteractive, flags: .enforceQoS) { next(n + 1) }
        }
        queue.async { next(0) }
    }
    #endif

    private func sent() { decoding.withLock { picked += 1 } }

    private func listen(_ e: AVAudioEngine) throws {
        if !plain { try e.inputNode.setVoiceProcessingEnabled(true) }
        let format = e.inputNode.outputFormat(forBus: 0)
        #if targetEnvironment(simulator)
        if format.sampleRate == 0 || format.channelCount == 0 { return pretend() }
        #endif
        guard format.sampleRate > 0, let encoder = OpusEncoder(channels: 1, bitrate: 48_000) else { return }
        nonisolated(unsafe) let enc = encoder // both used only on `work`
        nonisolated(unsafe) let resampler = Resampler(from: format.sampleRate)
        let work = DispatchQueue(label: "bubble.microphone", qos: .userInteractive), send = send
        let count: @Sendable () -> Void = { [weak self] in self?.sent() }
        // A sink gets every few milliseconds; a tap would wait for a tenth of a second.
        let sink = AVAudioSinkNode { _, n, list in
            let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            guard let p = b.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let samples = Array(UnsafeBufferPointer(start: p, count: Int(n)))
            work.async {
                resampler.convert(samples) { s in
                    for f in enc.encode(s) { send(f); count() }
                }
            }
            return noErr
        }
        e.attach(sink)
        e.connect(e.inputNode, to: sink, format: format)
    }
}

/// To 48 kHz, for microphones that run at another rate.
private final class Resampler {
    private let converter: AVAudioConverter?
    private let from: AVAudioFormat, to: AVAudioFormat

    init(from rate: Double) {
        from = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        to = AVAudioFormat(standardFormatWithSampleRate: AudioWire.rate, channels: 1)!
        converter = rate == AudioWire.rate ? nil : AVAudioConverter(from: from, to: to)
    }

    func convert(_ s: [Float], _ use: (UnsafeBufferPointer<Float>) -> Void) {
        guard let converter else { return s.withUnsafeBufferPointer(use) }
        guard let i = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(s.count)),
              let o = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(s.count) * to.sampleRate / from.sampleRate) + 64) else { return }
        i.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { i.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
        var given = false, error: NSError?
        nonisolated(unsafe) let input = i
        converter.convert(to: o, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return input
        }
        if o.frameLength > 0 { use(UnsafeBufferPointer(start: o.floatChannelData![0], count: Int(o.frameLength))) }
    }
}
