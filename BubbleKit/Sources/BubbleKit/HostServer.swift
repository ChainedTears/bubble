import CryptoKit
import Foundation
import Network

/// Called on the server's queue.
public protocol HostServerDelegate: AnyObject, Sendable {
    func isPaired(_ key: Data) -> Bool
    func didPair(_ key: Data, name: String)
    func sessionBegan(_ session: HostSession)
    func sessionEnded(_ session: HostSession)
    func session(_ session: HostSession, received message: ControlMessage)
    /// Movement since the last call, in logical points.
    func session(_ session: HostSession, movedBy dx: Double, _ dy: Double, scrolledBy sx: Double, _ sy: Double)
    /// The phone's microphone: Opus frames in order, nil for each one lost.
    func session(_ session: HostSession, heard opus: Data?)
    /// A packet of the phone's camera, for a `VideoAssembler`.
    func session(_ session: HostSession, saw packet: Data)
}
extension HostServerDelegate { public func session(_ session: HostSession, heard opus: Data?) {}; public func session(_ session: HostSession, saw packet: Data) {} }

/// Accepts paired phones, one session at a time; a new one replaces the old.
public final class HostServer: @unchecked Sendable {
    public typealias Identity = Curve25519.KeyAgreement.PrivateKey
    static let maxWaiting = 16

    public let name: String
    private let identity: Identity
    private weak var delegate: (any HostServerDelegate)?
    private let queue = DispatchQueue(label: "bubble.host", qos: .userInteractive)
    private var listeners: [NWListener] = []
    private var waiting: [ObjectIdentifier: NWConnection] = [:]
    /// Greeted but not yet proven; dropped with their connection.
    private var unproven: [ObjectIdentifier: HostSession] = [:]
    private var invite: (secret: Data, expires: Date)?
    private var active: HostSession?
    private let builtIn: OneTimeSecret?
    private var system = "mac"

    public init(name: String, identity: Identity, delegate: any HostServerDelegate, builtIn: OneTimeSecret? = nil) {
        self.name = name; self.identity = identity; self.delegate = delegate; self.builtIn = builtIn
    }

    /// `ready` gets the port in use, or nil if listening failed.
    public func start(port: UInt16 = 47600, advertise: Bool = true, ready: @escaping @Sendable (UInt16?) -> Void) {
        do {
            let tcp = try NWListener(using: Wire.tcp, on: NWEndpoint.Port(rawValue: port)!)
            if advertise { tcp.service = .init(name: name, type: "_bubble._tcp") }
            tcp.newConnectionHandler = { [weak self] in self?.accept($0) }
            tcp.stateUpdateHandler = { [weak self, weak tcp] state in
                switch state {
                // Media uses the same number, so a client needs to know only one.
                case .ready: self?.startMedia(on: tcp!.port!, ready: ready)
                case .failed: ready(nil)
                default: break
                }
            }
            listeners = [tcp]
            tcp.start(queue: queue)
        } catch { ready(nil) }
    }

    private func startMedia(on port: NWEndpoint.Port, ready: @escaping @Sendable (UInt16?) -> Void) {
        guard listeners.count == 1, let udp = try? NWListener(using: Wire.udp, on: port) else { return ready(nil) }
        udp.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() }
            c.start(queue: queue)
            receiveMedia(c)
        }
        udp.stateUpdateHandler = { state in
            switch state {
            case .ready: ready(port.rawValue)
            case .failed: ready(nil)
            default: break
            }
        }
        listeners.append(udp)
        udp.start(queue: queue)
    }

    public func stop() {
        queue.sync {
            listeners.forEach { $0.cancel() }
            listeners = []
            waiting.values.forEach { $0.cancel() }
            active?.close()
        }
    }

    /// A new secret for one phone. Replaces any earlier one.
    public func makeInvite(addresses: [String], port: UInt16, system: String, lifetime: TimeInterval = 300) -> PairingInvite {
        let typed = TypedCode(addresses: addresses), secret = typed?.key ?? Data.random(32)
        queue.sync { invite = (secret, Date() + lifetime); self.system = system }
        var i = PairingInvite(name: name, system: system, addresses: addresses, port: port,
                              hostKey: identity.publicKey.rawRepresentation, secret: secret)
        i.typed = typed?.text
        return i
    }

    public func cancelInvite() { queue.sync { invite = nil } }

    // MARK: Handshake

    private func accept(_ c: NWConnection) {
        guard waiting.count < Self.maxWaiting else { return c.cancel() }
        let id = ObjectIdentifier(c)
        waiting[id] = c
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.waiting.removeValue(forKey: id)?.cancel() }
        c.read(5) { [weak self] head in
            guard let self, let head, head.prefix(4) == Wire.magic, let mode = head.last, mode <= 3 else { return self?.drop(c) ?? () }
            if mode == 3 { return introduce(c) }
            c.readFrame(limit: 1024) { [weak self] m1 in
                guard let self else { return }
                guard let m1 else { return drop(c) }
                greet(c, m1, mode)
            }
        }
    }

    /// Someone with the typed code asks who this is. Answered only while a code shows.
    private func introduce(_ c: NWConnection) {
        guard let i = invite, i.expires > Date(),
              let body = try? JSONEncoder().encode(Introduction(name: name, system: system, key: identity.publicKey.rawRepresentation)) else { return drop(c) }
        c.send(content: Wire.framed(body), completion: .contentProcessed { [weak self] _ in
            self?.queue.asyncAfter(deadline: .now() + 1) { self?.drop(c) }
        })
    }

    private func drop(_ c: NWConnection) {
        waiting[ObjectIdentifier(c)] = nil
        c.cancel()
    }

    private func greet(_ c: NWConnection, _ m1: Data, _ mode: UInt8) {
        let pairing = mode != 0
        if let i = invite, i.expires < Date() { invite = nil }
        // A link made ahead of time works like a code whenever no code is showing.
        let secret = mode == 0 ? nil : mode == 1 ? invite?.secret ?? builtIn?.current : builtIn?.current
        guard !pairing || secret != nil,
              var noise = try? NoiseHandshake.host(identity: identity, prologue: Wire.prologue, psk: secret),
              let payload = try? noise.readFirst(m1), let hello = try? JSONDecoder().decode(Hello.self, from: payload),
              let key = noise.remoteStatic?.rawRepresentation,
              pairing || delegate?.isPaired(key) == true else { return drop(c) }
        let welcome = Welcome(name: name, session: .random(in: 1...UInt32.max), mediaKey: .random(32))
        guard let body = try? JSONEncoder().encode(welcome), let (m2, keys) = try? noise.writeSecond(body) else { return drop(c) }
        c.send(content: Wire.framed(m2), completion: .idempotent)

        let channel = ControlChannel(c, keys, queue: queue)
        let session = HostSession(channel, id: welcome.session, key: welcome.mediaKey, clientName: String(hello.name.prefix(100)), queue: queue)
        let id = ObjectIdentifier(c)
        unproven[id] = session
        channel.onClose = { [weak self] in self?.waiting[id] = nil; self?.unproven[id] = nil }
        // Only the first message proves the phone holds its key (and, when
        // pairing, saw the code). Until then nothing is stored or started.
        channel.onMessage = { [weak self, weak session] first in
            guard let self, let session else { return }
            if pairing {
                // Refused if it was used or replaced meanwhile.
                if invite?.secret == secret { invite = nil } else {
                    guard let builtIn, builtIn.current == secret, builtIn.spend() else { return session.close() }
                }
                delegate?.didPair(key, name: session.clientName)
                // Only being introduced: whoever is connected now stays so.
                if case .ping(let id) = first { return session.channel.send(.pong(id: id)) }
            }
            waiting[id] = nil
            unproven[id] = nil
            begin(session)
            handle(first, session)
        }
        channel.start()
    }

    private func begin(_ session: HostSession) {
        active?.close()
        active = session
        session.channel.onMessage = { [weak self, weak session] in if let self, let session { handle($0, session) } }
        session.channel.onClose = { [weak self, weak session] in
            guard let self, let session else { return }
            session.endMedia()
            if active === session { active = nil }
            delegate?.sessionEnded(session)
        }
        delegate?.sessionBegan(session)
    }

    private func handle(_ m: ControlMessage, _ s: HostSession) {
        switch m {
        case .ping(let id): s.channel.send(.pong(id: id))
        case .bye: s.close()
        case .button(_, _, _, let at):
            move(s, at) // so the click lands where the finger was
            delegate?.session(s, received: m)
        default: delegate?.session(s, received: m)
        }
    }

    private func move(_ s: HostSession, _ t: PointerTotals) {
        if let d = s.pointer.advance(to: t) { delegate?.session(s, movedBy: d.dx, d.dy, scrolledBy: d.scrollX, d.scrollY) }
    }

    // MARK: Media

    private func receiveMedia(_ c: NWConnection) {
        c.receiveMessage { [weak self] packet, _, _, error in
            guard let self, error == nil else { return c.cancel() }
            if let packet, !packet.isEmpty {
                // Whoever holds the session key is the phone, whatever its address is now.
                guard let s = active, let payload = s.opened(packet) else {
                    if active?.media !== c { return c.cancel() }
                    return receiveMedia(c)
                }
                if s.media !== c {
                    s.media?.cancel()
                    s.media = c
                }
                if let t = MediaPayload.readPointer(payload) { move(s, t) }
                else if payload.first == MediaPayload.audioKind { for f in s.hearing.receive(payload) { delegate?.session(s, heard: f) } }
                else if payload.first == MediaPayload.cameraKind { delegate?.session(s, saw: payload) }
            }
            receiveMedia(c)
        }
    }
}

public final class HostSession: @unchecked Sendable {
    public let clientName: String
    let channel: ControlChannel
    private let queue: DispatchQueue
    private var sealer: MediaSealer
    private var opener: MediaOpener
    fileprivate(set) var media: NWConnection?
    fileprivate var pointer = PointerTracker()
    fileprivate var hearing = AudioOrder()
    private var sound = AudioSender()
    private var frame: UInt32 = 0
    private var cursorSequence: UInt32 = 0
    private var outbox: [Data] = []
    private var draining = false
    /// A keyframe sent all at once overflows buffers along the way, so packets
    /// go out in small groups, at up to about 450 Mbit/s.
    private static let group = 24, gap = DispatchTimeInterval.microseconds(500)

    init(_ channel: ControlChannel, id: UInt32, key: Data, clientName: String, queue: DispatchQueue) {
        self.channel = channel; self.queue = queue; self.clientName = clientName
        sealer = MediaSealer(session: id, master: key, direction: .hostToClient)
        opener = MediaOpener(session: id, master: key, direction: .clientToHost)
    }

    fileprivate func opened(_ p: Data) -> Data? { try? opener.open(p) }
    fileprivate func endMedia() { media?.cancel(); media = nil }
    fileprivate func close() { channel.close() }

    /// Safe from any thread.
    public func send(_ m: ControlMessage) { queue.async { self.channel.send(m) } }
    public func end() { queue.async { self.channel.send(.bye); self.channel.close() } }

    public func sendVideo(_ data: Data, keyframe: Bool, captureMs: UInt32, redundancy: Double = 0.15) {
        guard !data.isEmpty, data.count <= VideoPacket.maxFrame else { return }
        queue.async { [self] in
            guard media != nil else { return }
            let packets = VideoPacket.split(data, id: frame, keyframe: keyframe, captureMs: captureMs, redundancy: redundancy)
            frame += 1
            outbox.append(contentsOf: packets)
            if !draining { drain() }
        }
    }

    /// One Opus frame of the computer's sound.
    public func sendSound(_ opus: Data) {
        queue.async { [self] in if let media { send(sound.packet(opus), on: media) } }
    }

    /// For tests: a frame that never arrives.
    public func skipFrame() { queue.async { self.frame += 1 } }

    private func drain() {
        guard let media, !outbox.isEmpty else { outbox = []; draining = false; return }
        draining = true
        let now = outbox.prefix(Self.group)
        media.batch { for p in now { send(p, on: media) } }
        outbox.removeFirst(now.count)
        queue.asyncAfter(deadline: .now() + Self.gap) { [weak self] in self?.drain() }
    }

    /// `applied` movement is filled in here, where it is known.
    public func sendCursor(x: Double, y: Double, visible: Bool) {
        queue.async { [self] in
            guard let media else { return }
            cursorSequence += 1
            let u = CursorUpdate(x: Float(x), y: Float(y), appliedX: pointer.applied.x, appliedY: pointer.applied.y, visible: visible)
            send(MediaPayload.cursor(u, sequence: cursorSequence), on: media)
        }
    }

    private func send(_ payload: Data, on c: NWConnection) {
        if let p = try? sealer.seal(payload) { c.send(content: p, completion: .idempotent) }
    }
}
