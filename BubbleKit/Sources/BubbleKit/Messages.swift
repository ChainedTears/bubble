import Foundation

/// Running totals since the session began, in the remote desktop's logical
/// points. Totals instead of steps means a lost datagram loses no movement,
/// and a click can carry the exact position it belongs to.
public struct PointerTotals: Codable, Equatable, Sendable {
    public var x = 0.0, y = 0.0, scrollX = 0.0, scrollY = 0.0
    /// Orders datagrams against each other and against clicks.
    public var sequence: UInt32 = 0
    public init() {}
}

public struct StreamRequest: Codable, Equatable, Sendable {
    public enum Codec: String, Codable, Sendable { case hevc, h264 }
    /// In pixels.
    public var width: Int, height: Int
    /// Pixels per logical point on the remote desktop.
    public var scale: Double
    public var frameRate: Int
    public var bitrate: Int
    public var codec: Codec
    public init(width: Int, height: Int, scale: Double, frameRate: Int, bitrate: Int, codec: Codec) {
        self.width = width; self.height = height; self.scale = scale
        self.frameRate = frameRate; self.bitrate = bitrate; self.codec = codec
    }

    /// What a host may act on: a client's numbers are never trusted as they are.
    public var clamped: StreamRequest {
        var r = self
        r.width = min(max(width, 320), 7680) & ~1
        r.height = min(max(height, 320), 7680) & ~1
        r.scale = scale.isFinite ? min(max(scale, 1), 4) : 2
        r.frameRate = min(max(frameRate, 15), 120)
        r.bitrate = min(max(bitrate, 1_000_000), 200_000_000)
        return r
    }
}

/// Control channel messages, as JSON: {"name":{fields}}. The Rust host reads
/// the same shape with serde's default enum representation.
public enum ControlMessage: Codable, Equatable, Sendable {
    public enum Button: String, Codable, Sendable { case left, right, middle }

    // Client to host
    case start(request: StreamRequest)
    case requestKeyframe
    case button(button: Button, down: Bool, clicks: Int, at: PointerTotals)
    /// USB HID keyboard usage, so it means the same key on every system.
    case key(usage: UInt16, down: Bool)
    /// Typed text that has no key, such as from the on-screen keyboard.
    case text(text: String)

    // Host to client
    /// Sent before the first frame, and again whenever the size changes.
    case started(width: Int, height: Int, scale: Double, codec: StreamRequest.Codec)
    /// PNG, with its size and hot spot in logical points.
    case cursorImage(png: Data, width: Double, height: Double, hotX: Double, hotY: Double)
    case problem(message: String)
    /// What this computer can do, by `Ability` name; sent with `started`.
    case abilities(names: [String])
    case cameraKeyframe

    // Client to host
    /// Whether to send the computer's sound.
    case sound(on: Bool)
    case microphone(on: Bool)
    case camera(on: Bool)
    /// For games: movement is passed on as it is, and the pointer is in the picture.
    case game(on: Bool)

    // Either way
    case clipboardImage(png: Data)
    /// Files: start, parts, end, answered by acks as parts are stored and by
    /// done once the file is in place. Ids are random, so both ways can overlap.
    case fileStart(id: UInt32, name: String, size: Int64)
    case filePart(id: UInt32, data: Data)
    case fileEnd(id: UInt32)
    case fileAck(id: UInt32, received: Int64)
    case fileDone(id: UInt32)
    case fileStop(id: UInt32)
    case ping(id: UInt32)
    case pong(id: UInt32)
    case clipboard(text: String)
    case bye
}

public enum Ability: String, CaseIterable, Sendable { case sound, microphone, camera, gamepad, files, game }

/// A whole gamepad, so a lost datagram is made good by the next one.
public struct GamepadState: Equatable, Sendable {
    /// Bits in the order of `Button`.
    public var buttons: UInt32 = 0
    /// Right and down are positive.
    public var leftX: Int16 = 0, leftY: Int16 = 0, rightX: Int16 = 0, rightY: Int16 = 0
    public var leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0
    public enum Button: Int, CaseIterable, Sendable { case a, b, x, y, leftShoulder, rightShoulder, select, start, home, leftStick, rightStick, up, down, left, right }
    public init() {}
    public mutating func set(_ b: Button, _ on: Bool) { if on { buttons |= 1 << b.rawValue } else { buttons &= ~(1 << b.rawValue) } }
    public static func axis(_ v: Float) -> Int16 { v.isFinite ? Int16((min(max(v, -1), 1) * 32767).rounded()) : 0 }
    public static func trigger(_ v: Float) -> UInt8 { v.isFinite ? UInt8((min(max(v, 0), 1) * 255).rounded()) : 0 }
}

struct Hello: Codable { var name: String }
struct Welcome: Codable { var name: String; var session: UInt32; var mediaKey: Data }

/// Where the host says the pointer is, and which movement that includes.
public struct CursorUpdate: Equatable, Sendable {
    public var x: Float, y: Float
    public var appliedX: Double, appliedY: Double
    public var visible: Bool
    public init(x: Float, y: Float, appliedX: Double, appliedY: Double, visible: Bool) {
        self.x = x; self.y = y; self.appliedX = appliedX; self.appliedY = appliedY; self.visible = visible
    }

    /// Position to draw now: the host's, plus movement it hasn't seen yet.
    public func predicted(_ totals: PointerTotals) -> (x: Double, y: Double) {
        (Double(x) + totals.x - appliedX, Double(y) + totals.y - appliedY)
    }
}

/// Payloads inside media datagrams; video is in VideoPacket. Little-endian.
enum MediaPayload {
    static let pointerKind: UInt8 = 2, cursorKind: UInt8 = 3, helloKind: UInt8 = 4
    static let audioKind: UInt8 = 5, cameraKind: UInt8 = 6, gamepadKind: UInt8 = 7

    /// Each packet repeats the one before it, so a single loss is not heard.
    static func audio(_ now: Data, before: Data, sequence: UInt32) -> Data {
        var d = Data([audioKind])
        d.appendLE(sequence)
        d.appendLE(UInt16(before.count))
        return d + before + now
    }

    static func readAudio(_ d: Data) -> (now: Data, before: Data, sequence: UInt32)? {
        guard d.first == audioKind, let seq: UInt32 = d.readLE(at: 1), let n: UInt16 = d.readLE(at: 5),
              d.count > 7 + Int(n) else { return nil }
        let body = d.dropFirst(7)
        return (Data(body.dropFirst(Int(n))), Data(body.prefix(Int(n))), seq)
    }

    /// `state` is nil when the gamepad has gone.
    static func gamepad(_ g: GamepadState?, index: UInt8, sequence: UInt32) -> Data {
        let s = g ?? GamepadState()
        var d = Data([gamepadKind, index, g == nil ? 0 : 1])
        d.appendLE(sequence)
        d.appendLE(s.buttons)
        for v in [s.leftX, s.leftY, s.rightX, s.rightY] { d.appendLE(v) }
        return d + [s.leftTrigger, s.rightTrigger]
    }

    static func pointer(_ t: PointerTotals) -> Data {
        var d = Data([pointerKind])
        d.appendLE(t.sequence)
        for v in [t.x, t.y, t.scrollX, t.scrollY] { d.appendLE(v.bitPattern) }
        return d
    }

    static func readPointer(_ d: Data) -> PointerTotals? {
        guard d.first == pointerKind, d.count == 37, let seq: UInt32 = d.readLE(at: 1) else { return nil }
        let v = (0..<4).map { Double(bitPattern: d.readLE(at: 5 + $0 * 8)!) }
        guard v.allSatisfy(\.isFinite) else { return nil }
        var t = PointerTotals()
        (t.x, t.y, t.scrollX, t.scrollY, t.sequence) = (v[0], v[1], v[2], v[3], seq)
        return t
    }

    static func cursor(_ c: CursorUpdate, sequence: UInt32) -> Data {
        var d = Data([cursorKind, c.visible ? 1 : 0])
        d.appendLE(sequence)
        d.appendLE(c.x.bitPattern); d.appendLE(c.y.bitPattern)
        d.appendLE(c.appliedX.bitPattern); d.appendLE(c.appliedY.bitPattern)
        return d
    }

    static func readCursor(_ d: Data) -> (CursorUpdate, sequence: UInt32)? {
        guard d.first == cursorKind, d.count == 30, let seq: UInt32 = d.readLE(at: 2) else { return nil }
        let c = CursorUpdate(
            x: Float(bitPattern: d.readLE(at: 6)!), y: Float(bitPattern: d.readLE(at: 10)!),
            appliedX: Double(bitPattern: d.readLE(at: 14)!), appliedY: Double(bitPattern: d.readLE(at: 22)!),
            visible: d[d.startIndex + 1] == 1)
        guard c.x.isFinite, c.y.isFinite, c.appliedX.isFinite, c.appliedY.isFinite else { return nil }
        return (c, seq)
    }
}

/// Turns totals into steps on the host, ignoring anything older than was applied.
public struct PointerTracker: Sendable {
    public private(set) var applied = PointerTotals()
    public init() {}
    public mutating func advance(to t: PointerTotals) -> (dx: Double, dy: Double, scrollX: Double, scrollY: Double)? {
        guard t.sequence > applied.sequence, [t.x, t.y, t.scrollX, t.scrollY].allSatisfy(\.isFinite) else { return nil }
        defer { applied = t }
        return (t.x - applied.x, t.y - applied.y, t.scrollX - applied.scrollX, t.scrollY - applied.scrollY)
    }
}
