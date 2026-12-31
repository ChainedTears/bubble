import CryptoKit
import Foundation
import Network

/// The phone's side of a session. Callbacks arrive on a private queue.
public final class ClientSession: @unchecked Sendable {
    public struct Target: Sendable {
        public var addresses: [String]
        public var port: UInt16
        public var hostKey: Data
        /// Present only the first time, from the QR code.
        public var secret: Data?
        /// The one built into this copy of the app, tried alongside being known already.
        public var builtIn: Data?
        public init(addresses: [String], port: UInt16, hostKey: Data, secret: Data? = nil, builtIn: Data? = nil) {
            self.addresses = addresses; self.port = port; self.hostKey = hostKey; self.secret = secret; self.builtIn = builtIn
        }
    }

    public struct Handlers: Sendable {
        public var frame: @Sendable (VideoFrame) -> Void = { _ in }
        public var cursor: @Sendable (CursorUpdate) -> Void = { _ in }
        /// The computer's sound: Opus frames in order, nil for each one lost.
        public var sound: @Sendable (Data?) -> Void = { _ in }
        public var message: @Sendable (ControlMessage) -> Void = { _ in }
        public var closed: @Sendable () -> Void = {}
        public init() {}
    }

    public let hostName: String
    /// The address that answered.
    public let address: String
    private let queue: DispatchQueue
    private let channel: ControlChannel
    private let media: NWConnection
    private var sealer: MediaSealer
    private var opener: MediaOpener
    private var assembler = VideoAssembler()
    private var handlers = Handlers()
    private var totals = PointerTotals()
    private var cursorSequence: UInt32 = 0
    private var lastKeyframeRequest: DispatchTime? // zero won't do: DispatchTime reads it as "now"
    private var timer: DispatchSourceTimer?
    private var hearing = AudioOrder()
    private var microphone = AudioSender()
    private var cameraFrame: UInt32 = 0
    private var gamepadSequence: UInt32 = 0
    private var ended = false

    // MARK: Connecting

    /// Tries every address at once and uses the first that completes the
    /// handshake, which only the right computer can.
    public static func connect(
        to target: Target, identity: Curve25519.KeyAgreement.PrivateKey, name: String, timeout: Double = 8
    ) async throws -> ClientSession {
        try await withThrowingTaskGroup(of: ClientSession?.self) { group in
            var ways: [(mode: UInt8, secret: Data?)] = [target.secret.map { (1, $0) } ?? (0, nil)]
            if target.secret == nil, let b = target.builtIn { ways.append((2, b)) }
            for a in target.addresses {
                for way in ways { group.addTask { try? await dial(a, target, way, identity, name) } }
            }
            group.addTask { try await Task.sleep(for: .seconds(timeout)); throw ChannelError.timedOut }
            var left = target.addresses.count * ways.count
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let session = result { return session }
                left -= 1
                if left == 0 { throw ChannelError.refused }
            }
            throw ChannelError.refused
        }
    }

    /// Uses up an invite without starting a session, so that connecting needs no
    /// code from then on. Returns once the computer has confirmed it.
    public static func pair(with i: PairingInvite, identity: Curve25519.KeyAgreement.PrivateKey, name: String) async throws {
        let s = try await connect(to: .init(addresses: i.addresses, port: i.port, hostKey: i.hostKey, secret: i.secret), identity: identity, name: name)
        defer { s.end() }
        let once = Once<Void>()
        try await withCheckedThrowingContinuation { k in
            once.set(k)
            s.queue.async {
                s.channel.onMessage = { if case .pong = $0 { once.finish(.success(())) } }
                s.channel.onClose = { once.finish(.failure(ChannelError.refused)) }
                s.channel.start()
                s.channel.send(.ping(id: 0))
            }
            s.queue.asyncAfter(deadline: .now() + 6) { once.finish(.failure(ChannelError.timedOut)) }
        }
    }

    /// Finds the computer that shows this code. The answer is only a claim
    /// until `connect` has used the invite, which proves both saw the code.
    public static func find(_ code: TypedCode, port: UInt16 = 47600, timeout: Double = 8) async throws -> PairingInvite {
        try await withThrowingTaskGroup(of: PairingInvite?.self) { group in
            let key = code.key
            for a in code.addresses {
                group.addTask {
                    guard let i = try? await ask(a, port) else { return nil }
                    return PairingInvite(name: i.name, system: i.system, addresses: code.addresses, port: port, hostKey: i.key, secret: key)
                }
            }
            group.addTask { try await Task.sleep(for: .seconds(timeout)); throw ChannelError.timedOut }
            var left = code.addresses.count
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let i = result { return i }
                left -= 1
                if left == 0 { break }
            }
            throw ChannelError.refused
        }
    }

    /// Whether anything listens there.
    public static func answers(_ addresses: [String], port: UInt16) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for a in addresses { group.addTask { await listens(a, port) } }
            for await up in group where up { group.cancelAll(); return true }
            return false
        }
    }

    private static func listens(_ address: String, _ port: UInt16) async -> Bool {
        let c = NWConnection(host: .init(address), port: .init(rawValue: port)!, using: .tcp)
        let states = AsyncStream<Bool> { out in
            c.stateUpdateHandler = { state in
                switch state {
                case .ready: out.yield(true)
                // `waiting` covers refused and unreachable; neither is worth waiting out here.
                case .failed, .waiting, .cancelled: out.yield(false)
                default: break
                }
            }
            c.start(queue: .global(qos: .userInitiated))
            Task { try? await Task.sleep(for: .seconds(3)); out.yield(false) }
        }
        defer { c.cancel() }
        for await up in states { return up }
        return false
    }

    private static func ask(_ address: String, _ port: UInt16) async throws -> Introduction {
        let c = NWConnection(host: .init(address), port: .init(rawValue: port)!, using: Wire.tcp), once = Once<Introduction>()
        defer { c.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                once.set(k)
                c.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        c.stateUpdateHandler = nil
                        c.send(content: Wire.magic + Data([3]), completion: .idempotent)
                        c.readFrame(limit: 2048) { d in
                            if let d, let i = try? JSONDecoder().decode(Introduction.self, from: d), i.key.count == 32 { once.finish(.success(i)) }
                            else { once.finish(.failure(ChannelError.refused)) }
                        }
                    case .failed, .cancelled: once.finish(.failure(ChannelError.closed))
                    default: break
                    }
                }
                c.start(queue: .global(qos: .userInitiated))
            }
        } onCancel: { once.finish(.failure(CancellationError())) }
    }

    private static func dial(
        _ address: String, _ target: Target, _ way: (mode: UInt8, secret: Data?), _ identity: Curve25519.KeyAgreement.PrivateKey, _ name: String
    ) async throws -> ClientSession {
        let queue = DispatchQueue(label: "bubble.client", qos: .userInteractive)
        let port = NWEndpoint.Port(rawValue: target.port)!
        let c = NWConnection(host: .init(address), port: port, using: Wire.tcp)
        let once = Once<ClientSession>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                once.set(k)
                c.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        c.stateUpdateHandler = nil
                        shake(c, address, target, way, identity, name, queue) { once.finish($0) }
                    case .failed, .cancelled: once.finish(.failure(ChannelError.closed))
                    default: break
                    }
                }
                c.start(queue: queue)
            }
        } onCancel: {
            // Losing addresses are dropped; a finished session is unaffected.
            if once.finish(.failure(CancellationError())) { c.cancel() }
        }
    }

    private static func shake(
        _ c: NWConnection, _ address: String, _ target: Target, _ way: (mode: UInt8, secret: Data?), _ identity: Curve25519.KeyAgreement.PrivateKey,
        _ name: String, _ queue: DispatchQueue, _ done: @escaping @Sendable (Result<ClientSession, any Error>) -> Bool
    ) {
        do {
            var noise = try NoiseHandshake.client(
                identity: identity, host: .init(rawRepresentation: target.hostKey), prologue: Wire.prologue, psk: way.secret)
            let m1 = try noise.writeFirst(JSONEncoder().encode(Hello(name: name)))
            c.send(content: Wire.magic + Data([way.mode]) + Wire.framed(m1), completion: .idempotent)
            let waiting = noise
            c.readFrame { m2 in
                do {
                    guard let m2 else { throw ChannelError.refused }
                    var noise = waiting
                    let (body, keys) = try noise.readSecond(m2)
                    let welcome = try JSONDecoder().decode(Welcome.self, from: body)
                    guard welcome.mediaKey.count == 32 else { throw ChannelError.malformed }
                    let udp = NWConnection(host: .init(address), port: .init(rawValue: target.port)!, using: Wire.udp)
                    let s = ClientSession(ControlChannel(c, keys, queue: queue), udp, welcome, address, queue)
                    if !done(.success(s)) { c.cancel() } // another address won
                } catch { c.cancel(); _ = done(.failure(error)) }
            }
        } catch { c.cancel(); _ = done(.failure(error)) }
    }

    private init(_ channel: ControlChannel, _ media: NWConnection, _ w: Welcome, _ address: String, _ queue: DispatchQueue) {
        self.channel = channel; self.media = media; self.address = address; self.queue = queue
        hostName = w.name
        sealer = MediaSealer(session: w.session, master: w.mediaKey, direction: .clientToHost)
        opener = MediaOpener(session: w.session, master: w.mediaKey, direction: .hostToClient)
    }

    // MARK: Running

    public func start(_ request: StreamRequest, handlers: Handlers) {
        queue.async { [self] in
            self.handlers = handlers
            channel.onMessage = { [weak self] m in
                guard let self else { return }
                switch m {
                case .ping(let id): channel.send(.pong(id: id))
                case .bye: finish()
                default: self.handlers.message(m)
                }
            }
            channel.onClose = { [weak self] in self?.finish() }
            channel.start()
            media.start(queue: queue)
            receiveMedia()
            channel.send(.start(request: request))
            // Tells the host where to send video, keeps NATs open, and repeats
            // keyframe requests even when nothing at all is arriving.
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(250))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                sendMedia(Data([MediaPayload.helloKind]))
                recover()
            }
            t.resume()
            timer = t
        }
    }

    /// Media packets that arrived, out of those sent.
    public var delivery: (received: UInt64, sent: UInt64) { queue.sync { (opener.received, opener.sent) } }

    public func send(_ m: ControlMessage) { queue.async { self.channel.send(m) } }

    /// Steps in the remote desktop's logical points.
    public func move(dx: Double, dy: Double, scrollX: Double = 0, scrollY: Double = 0) {
        queue.async { [self] in
            totals.x += dx; totals.y += dy; totals.scrollX += scrollX; totals.scrollY += scrollY
            totals.sequence += 1
            sendMedia(MediaPayload.pointer(totals))
        }
    }

    public func button(_ b: ControlMessage.Button, down: Bool, clicks: Int = 1) {
        queue.async { [self] in
            totals.sequence += 1
            channel.send(.button(button: b, down: down, clicks: clicks, at: totals))
        }
    }

    /// One Opus frame from the microphone.
    public func sendMicrophone(_ opus: Data) { queue.async { [self] in sendMedia(microphone.packet(opus)) } }

    public func sendCamera(_ frame: Data, keyframe: Bool, captureMs: UInt32) {
        guard !frame.isEmpty, frame.count <= VideoPacket.maxFrame else { return }
        queue.async { [self] in
            for p in VideoPacket.split(frame, id: cameraFrame, keyframe: keyframe, captureMs: captureMs, redundancy: 0.2, kind: MediaPayload.cameraKind) { sendMedia(p) }
            cameraFrame += 1
        }
    }

    /// Repeat at least every 300 ms while a gamepad is there; nil when it goes.
    public func sendGamepad(_ g: GamepadState?, index: UInt8 = 0) {
        queue.async { [self] in
            gamepadSequence += 1
            sendMedia(MediaPayload.gamepad(g, index: index, sequence: gamepadSequence))
        }
    }

    public func end() { queue.async { self.channel.send(.bye); self.finish() } }

    private func finish() {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        channel.close()
        media.cancel()
        handlers.closed()
        handlers = Handlers()
    }

    private func sendMedia(_ payload: Data) {
        guard !ended, let p = try? sealer.seal(payload) else { return }
        media.send(content: p, completion: .idempotent)
    }

    private func receiveMedia() {
        media.receiveMessage { [weak self] packet, _, _, error in
            guard let self, !ended else { return }
            if let packet { received(packet) }
            // A refused datagram (the host restarting) is not the end; TCP decides that.
            if error == nil { receiveMedia() }
            else { queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.receiveMedia() } }
        }
    }

    private func received(_ packet: Data) {
        guard !ended, let payload = try? opener.open(packet) else { return }
        if payload.first == VideoPacket.kind {
            for f in assembler.receive(payload) { handlers.frame(f) }
            recover()
        } else if let (c, seq) = MediaPayload.readCursor(payload), seq > cursorSequence {
            cursorSequence = seq
            handlers.cursor(c)
        } else if payload.first == MediaPayload.audioKind {
            for f in hearing.receive(payload) { handlers.sound(f) }
        }
    }

    private func recover() {
        guard assembler.needsKeyframe else { return }
        if let last = lastKeyframeRequest, DispatchTime.now() < last + .milliseconds(200) { return }
        lastKeyframeRequest = .now()
        channel.send(.requestKeyframe)
    }
}

/// Resumes a continuation at most once, from any thread.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var early: Result<T, any Error>?
    private var finished = false

    func set(_ k: CheckedContinuation<T, any Error>) {
        lock.lock(); defer { lock.unlock() }
        if let early { k.resume(with: early) } else { continuation = k }
    }

    @discardableResult func finish(_ r: Result<T, any Error>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return false }
        finished = true
        if let continuation { continuation.resume(with: r) } else { early = r }
        continuation = nil
        return true
    }
}
