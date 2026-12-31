import CryptoKit
import Foundation
import Testing
@testable import BubbleKit

/// Records what a host is told, for real sessions over loopback.
final class FakeHost: HostServerDelegate, @unchecked Sendable {
    let lock = NSLock()
    private var _paired: Set<Data> = [], _messages: [ControlMessage] = [], _moved = (0.0, 0.0), _session: HostSession?, _ended = 0
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    var paired: Set<Data> { get { locked { _paired } } set { locked { _paired = newValue } } }
    var messages: [ControlMessage] { locked { _messages } }
    var moved: (Double, Double) { locked { _moved } }
    var session: HostSession? { locked { _session } }
    var ended: Int { locked { _ended } }

    func isPaired(_ key: Data) -> Bool { paired.contains(key) }
    func didPair(_ key: Data, name: String) { locked { _ = _paired.insert(key) } }
    func sessionBegan(_ s: HostSession) { locked { _session = s } }
    func sessionEnded(_ s: HostSession) { locked { _ended += 1 } }
    func session(_ s: HostSession, received m: ControlMessage) { locked { _messages.append(m) } }
    func session(_ s: HostSession, movedBy dx: Double, _ dy: Double, scrolledBy sx: Double, _ sy: Double) {
        locked { _moved.0 += dx; _moved.1 += dy }
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    func with<R>(_ f: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&v) }
}

func eventually(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let end = Date() + seconds
    while Date() < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}

@Suite(.serialized) struct SessionTests {
    let request = StreamRequest(width: 1878, height: 2670, scale: 2, frameRate: 120, bitrate: 40_000_000, codec: .hevc)

    func startHost(builtIn: OneTimeSecret? = nil) async throws -> (HostServer, FakeHost, UInt16) {
        let fake = FakeHost()
        let server = HostServer(name: "Test Mac", identity: Key(), delegate: fake, builtIn: builtIn)
        for _ in 0..<5 {
            let port: UInt16? = await withCheckedContinuation { k in
                let once = Box(false)
                server.start(port: .random(in: 49152...65000), advertise: false) { p in
                    if once.with({ let was = $0; $0 = true; return !was }) { k.resume(returning: p) }
                }
            }
            if let port { return (server, fake, port) }
        }
        throw ChannelError.closed
    }

    @Test func typedCodeSurvivesTypingAndFindsTheHost() async throws {
        for a in [["mac.local", "192.168.1.20", "100.101.102.103"], ["10.0.0.5"], ["100.64.0.1"]] {
            let c = try #require(TypedCode(addresses: a))
            #expect(c.addresses == a.filter { $0.first!.isNumber })
            #expect(c.text.count == 23 && TypedCode(c.text) == c)
            #expect(TypedCode(c.text.lowercased().replacingOccurrences(of: "-", with: " ")) == c)
        }
        #expect(TypedCode(addresses: ["mac.local", "fe80::1"]) == nil)
        // One wrong letter is noticed fifteen times out of sixteen.
        let good = TypedCode(local: 0xC0A80114, tailscale: nil, secret: 12345).text
        let wrong = "0123456789ABCDEFGHJKMNPQRSTVWXYZ".filter { $0 != good[good.index(good.startIndex, offsetBy: 14)] }.map { l in
            var g = Array(good); g[14] = l; return TypedCode(String(g)) }
        #expect(wrong.filter { $0 != nil }.count < 6)

        let (server, fake, port) = try await startHost()
        defer { server.stop() }
        let shown = try #require(TypedCode(server.makeInvite(addresses: ["127.0.0.1"], port: port, system: "mac").typed ?? ""))
        let i = try await ClientSession.find(shown, port: port), me = Key()
        #expect(i.name == "Test Mac" && i.system == "mac")
        try await ClientSession.pair(with: i, identity: me, name: "Desk")
        #expect(fake.paired == [me.publicKey.rawRepresentation] && fake.session == nil, "introduced without a session")
        // Used up: nobody else gets in, or even an answer. The paired one needs no code.
        await #expect(throws: (any Error).self) { try await ClientSession.find(shown, port: port, timeout: 2) }
        let again = try await ClientSession.connect(to: .init(addresses: i.addresses, port: port, hostKey: i.hostKey), identity: me, name: "Desk")
        again.end()
    }

    @Test func pairThenStreamThenReconnect() async throws {
        let (server, fake, port) = try await startHost()
        defer { server.stop() }
        let phone = Key()
        let invite = try #require(PairingInvite(url: server.makeInvite(addresses: ["127.0.0.1"], port: port, system: "mac").url))
        var target = ClientSession.Target(addresses: invite.addresses, port: invite.port, hostKey: invite.hostKey, secret: invite.secret)
        let c = try await ClientSession.connect(to: target, identity: phone, name: "Test Phone")
        #expect(c.hostName == "Test Mac")
        #expect(fake.paired.isEmpty) // connecting alone must not pair

        let frames = Box([VideoFrame]()), cursors = Box([CursorUpdate]()), messages = Box([ControlMessage]()), closed = Box(false)
        var handlers = ClientSession.Handlers()
        handlers.frame = { f in frames.with { $0.append(f) } }
        handlers.cursor = { u in cursors.with { $0.append(u) } }
        handlers.message = { m in messages.with { $0.append(m) } }
        handlers.closed = { closed.with { $0 = true } }
        c.start(request, handlers: handlers)
        #expect(await eventually { fake.messages.contains(.start(request: request)) && fake.session?.media != nil })
        #expect(fake.paired == [phone.publicKey.rawRepresentation])
        let host = try #require(fake.session)
        #expect(host.clientName == "Test Phone")

        let big = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        host.sendVideo(big, keyframe: true, captureMs: 1)
        host.sendVideo(Data([1, 2, 3]), keyframe: false, captureMs: 2)
        #expect(await eventually { frames.with { $0.count } == 2 })
        #expect(frames.with { $0.first?.data } == big)

        // Movement reaches the host in order, with the click at its exact spot.
        for _ in 0..<100 { c.move(dx: 1, dy: -0.5) }
        c.button(.left, down: true)
        #expect(await eventually { fake.messages.contains { if case .button = $0 { true } else { false } } })
        #expect(fake.moved == (100, -50))
        host.sendCursor(x: 300, y: 200, visible: true)
        #expect(await eventually { cursors.with { $0.last?.appliedX } == 100 })
        var ahead = PointerTotals(); ahead.x = 110; ahead.y = -50
        #expect(try #require(cursors.with { $0.last }).predicted(ahead) == (310, 200))

        // Larger than one Noise message.
        let png = Data.random(200_000)
        host.send(.cursorImage(png: png, width: 20, height: 20, hotX: 1, hotY: 1))
        #expect(await eventually { messages.with { $0.contains(.cursorImage(png: png, width: 20, height: 20, hotX: 1, hotY: 1)) } })

        c.end()
        #expect(await eventually { fake.ended == 1 && closed.with { $0 } })

        target.secret = nil
        let again = try await ClientSession.connect(to: target, identity: phone, name: "Test Phone")
        again.start(request, handlers: .init())
        #expect(await eventually { fake.session !== host })
        again.end()
    }

    /// The app's own secret lets in the first phone without a code, then no other.
    @Test(arguments: [false, true]) func builtInSecretWorksOnce(asLink: Bool) async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let one = OneTimeSecret(file: file)
        let secret = try #require(one.create())
        let (server, fake, port) = try await startHost(builtIn: one)
        defer { server.stop(); try? FileManager.default.removeItem(at: file) }
        let key = server.makeInvite(addresses: ["x"], port: port, system: "mac").hostKey
        server.cancelInvite()
        var t = ClientSession.Target(addresses: ["127.0.0.1"], port: port, hostKey: key)
        if asLink { t.secret = secret } else { t.builtIn = secret }
        let phone = Key()
        let c = try await ClientSession.connect(to: t, identity: phone, name: "Mine")
        #expect(FileManager.default.fileExists(atPath: file.path)) // connecting alone must not use it up
        c.start(request, handlers: .init())
        #expect(await eventually { fake.paired == [phone.publicKey.rawRepresentation] })
        #expect(!FileManager.default.fileExists(atPath: file.path))
        c.end()
        await #expect(throws: (any Error).self) { _ = try await ClientSession.connect(to: t, identity: Key(), name: "Stranger") }
        t.secret = nil
        let again = try await ClientSession.connect(to: t, identity: phone, name: "Mine")
        again.start(request, handlers: .init())
        #expect(await eventually { fake.session?.clientName == "Mine" })
        again.end()
    }

    @Test func builtInSecretExpires() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let one = OneTimeSecret(file: file)
        #expect(one.create() != nil && one.current != nil)
        try FileManager.default.setAttributes([.modificationDate: Date() - 8 * 86400], ofItemAtPath: file.path)
        #expect(one.current == nil)
    }

    /// Real-sized frames at a real rate must arrive whole and in order.
    @Test func sustainedStream() async throws {
        let (server, fake, port) = try await startHost()
        defer { server.stop() }
        let phone = Key()
        fake.paired = [phone.publicKey.rawRepresentation]
        let key = server.makeInvite(addresses: ["x"], port: port, system: "mac").hostKey
        let c = try await ClientSession.connect(to: .init(addresses: ["127.0.0.1"], port: port, hostKey: key), identity: phone, name: "x")
        let ids = Box([UInt32]())
        var h = ClientSession.Handlers()
        h.frame = { f in ids.with { $0.append(f.id) } }
        c.start(request, handlers: h)
        #expect(await eventually { fake.session?.media != nil })
        let host = try #require(fake.session)
        for i in 0..<120 {
            host.sendVideo(Data(repeating: UInt8(i), count: i == 0 ? 400_000 : 42_000), keyframe: i == 0, captureMs: 0)
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(await eventually { ids.with { $0.count } == 120 }, "\(ids.with { $0.count }) of 120 frames")
        #expect(ids.with { $0 == $0.sorted() })
        c.end()
    }

    /// Frames that can't be used must make the phone ask for a keyframe, and
    /// keep asking until one arrives.
    @Test func lossAsksForKeyframe() async throws {
        let (server, fake, port) = try await startHost()
        defer { server.stop() }
        let phone = Key()
        fake.paired = [phone.publicKey.rawRepresentation]
        let key = server.makeInvite(addresses: ["x"], port: port, system: "mac").hostKey
        let c = try await ClientSession.connect(to: .init(addresses: ["127.0.0.1"], port: port, hostKey: key), identity: phone, name: "x")
        let ids = Box([UInt32]())
        var h = ClientSession.Handlers()
        h.frame = { f in ids.with { $0.append(f.captureMs) } }
        c.start(request, handlers: h)
        #expect(await eventually { fake.session?.media != nil })
        let host = try #require(fake.session)
        func asked() -> Int { fake.messages.filter { $0 == .requestKeyframe }.count }
        #expect(await eventually(2) { asked() >= 3 }) // nothing has arrived yet
        host.sendVideo(Data([1]), keyframe: true, captureMs: 1)
        #expect(await eventually { ids.with { $0 } == [1] })
        try await Task.sleep(for: .milliseconds(300))
        let before = asked()
        host.skipFrame() // lost on the way
        for i in 3..<8 { host.sendVideo(Data([1]), keyframe: false, captureMs: UInt32(i)) }
        #expect(await eventually(2) { asked() > before })
        host.sendVideo(Data([1]), keyframe: true, captureMs: 9)
        host.sendVideo(Data([1]), keyframe: false, captureMs: 10)
        #expect(await eventually { ids.with { $0 } == [1, 9, 10] })
        c.end()
    }

    @Test func strangersAndUsedCodesAreRefused() async throws {
        let (server, fake, port) = try await startHost()
        defer { server.stop() }
        let invite = server.makeInvite(addresses: ["127.0.0.1"], port: port, system: "mac")
        var t = ClientSession.Target(addresses: ["127.0.0.1"], port: port, hostKey: invite.hostKey)
        await #expect(throws: (any Error).self) { try await ClientSession.connect(to: t, identity: Key(), name: "x") }
        t.secret = Data.random(32)
        await #expect(throws: (any Error).self) { try await ClientSession.connect(to: t, identity: Key(), name: "x") }
        t.secret = invite.secret
        let first = try await ClientSession.connect(to: t, identity: Key(), name: "x")
        first.start(request, handlers: .init())
        #expect(await eventually { fake.paired.count == 1 })
        await #expect(throws: (any Error).self) { try await ClientSession.connect(to: t, identity: Key(), name: "y") }
        #expect(fake.paired.count == 1)
        first.end()
    }

    @Test func expiredCodeIsRefused() async throws {
        let (server, _, port) = try await startHost()
        defer { server.stop() }
        let i = server.makeInvite(addresses: ["127.0.0.1"], port: port, system: "mac", lifetime: -1)
        let t = ClientSession.Target(addresses: ["127.0.0.1"], port: port, hostKey: i.hostKey, secret: i.secret)
        await #expect(throws: (any Error).self) { try await ClientSession.connect(to: t, identity: Key(), name: "x") }
    }

    @Test func pointerIgnoresOldAndBadTotals() {
        var p = PointerTracker(), t = PointerTotals()
        t.x = 10; t.sequence = 5
        #expect(p.advance(to: t)?.dx == 10)
        t.x = 4; t.sequence = 3
        #expect(p.advance(to: t) == nil)
        t.x = .nan; t.sequence = 9
        #expect(p.advance(to: t) == nil)
        t.x = 12
        #expect(p.advance(to: t)?.dx == 2)
    }

    @Test func requestsAreClamped() {
        let r = StreamRequest(width: 1 << 40, height: -5, scale: .nan, frameRate: 9999, bitrate: 0, codec: .h264).clamped
        #expect(r == StreamRequest(width: 7680, height: 320, scale: 2, frameRate: 120, bitrate: 1_000_000, codec: .h264))
    }
}
