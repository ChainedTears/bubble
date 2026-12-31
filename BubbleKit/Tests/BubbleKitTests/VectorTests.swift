import CryptoKit
import Foundation
import Testing
@testable import BubbleKit

/// Fixed-input outputs that the Rust host must match. Regenerate with
/// BUBBLE_WRITE_VECTORS=1 after an intentional protocol change.
@Suite struct VectorTests {
    static let file = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appending(path: "../../../docs/vectors.json").standardized

    static func make() throws -> [String: String] {
        func key(_ b: UInt8) throws -> Key { try Key(rawRepresentation: Data(repeating: b, count: 32)) }
        var out: [String: String] = [:]
        for (name, psk) in [("ik", nil), ("ikpsk2", Data(repeating: 5, count: 32))] as [(String, Data?)] {
            let prologue = Data("bubble/1".utf8), host = try key(2)
            var c = try NoiseHandshake.client(identity: key(1), host: host.publicKey, prologue: prologue, psk: psk, ephemeral: key(3))
            var h = try NoiseHandshake.host(identity: host, prologue: prologue, psk: psk, ephemeral: key(4))
            let m1 = try c.writeFirst(Data("hello".utf8))
            _ = try h.readFirst(m1)
            var (m2, session) = try h.writeSecond(Data("welcome".utf8))
            out["\(name)_m1"] = m1.hex
            out["\(name)_m2"] = m2.hex
            out["\(name)_hash"] = session.handshakeHash.hex
            // CryptoKit's ChaChaPoly is deterministic for a given nonce.
            out["\(name)_h2c0"] = try session.send.seal(Data("frame".utf8)).hex
        }
        let master = Data(repeating: 9, count: 32)
        for (name, dir) in [("media_c2h", MediaKeys.Direction.clientToHost), ("media_h2c", .hostToClient)] {
            var s = MediaSealer(session: 0x01020304, master: master, direction: dir)
            _ = try s.seal(Data())
            out[name] = try s.seal(Data("packet".utf8)).hex
        }
        let data = (0..<5).map { i in (0..<8).map { UInt8(i * 16 + $0) } }
        out["fec_k5_m3"] = Data(ReedSolomon.parity(for: data, count: 3).flatMap { $0 }).hex
        // Two blocks, uneven split, padded tail.
        let frame = Data((0..<300_001).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) })
        let packets = VideoPacket.split(frame, id: 77, keyframe: true, captureMs: 1234, redundancy: 0.1)
        out["video_count"] = Data([UInt8(packets.count >> 8), UInt8(packets.count & 255)]).hex
        out["video_sha256"] = Data(SHA256.hash(data: packets.reduce(Data(), +))).hex
        var at = PointerTotals()
        (at.x, at.y, at.scrollY, at.sequence) = (1.5, -2, 3.25, 7)
        let messages: [ControlMessage] = [
            .start(request: .init(width: 1398, height: 2034, scale: 2, frameRate: 120, bitrate: 40_000_000, codec: .hevc)),
            .requestKeyframe, .button(button: .left, down: true, clicks: 2, at: at), .key(usage: 0xE3, down: false),
            .text(text: "héllo 🫧"), .started(width: 1398, height: 2034, scale: 2, codec: .h264),
            .cursorImage(png: Data([1, 2, 250]), width: 24, height: 24, hotX: 4, hotY: 3), .problem(message: "no"),
            .ping(id: 1), .pong(id: 2), .clipboard(text: "a/b"), .bye,
            .abilities(names: ["sound"]), .cameraKeyframe, .sound(on: true), .microphone(on: false), .camera(on: true), .game(on: true),
            .clipboardImage(png: Data([9])), .fileStart(id: 7, name: "a b.txt", size: 5_000_000_000), .filePart(id: 7, data: Data([1, 2])),
            .fileEnd(id: 7), .fileAck(id: 7, received: 2), .fileDone(id: 7), .fileStop(id: 7),
        ]
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        out["messages"] = try e.encode(messages).hex
        out["pointer"] = MediaPayload.pointer(at).hex
        out["cursor"] = MediaPayload.cursor(.init(x: 10.5, y: 20, appliedX: 1.5, appliedY: -2, visible: true), sequence: 9).hex
        out["audio"] = MediaPayload.audio(Data([4, 5]), before: Data([1, 2, 3]), sequence: 8).hex
        var pad = GamepadState()
        pad.set(.a, true); pad.set(.right, true)
        (pad.leftX, pad.leftY, pad.rightX, pad.rightY, pad.leftTrigger, pad.rightTrigger) = (-32767, 5, 6, 32767, 128, 255)
        out["gamepad"] = MediaPayload.gamepad(pad, index: 1, sequence: 3).hex
        out["gamepad_gone"] = MediaPayload.gamepad(nil, index: 1, sequence: 4).hex
        let code = TypedCode(local: 0xC0A80114, tailscale: 0x64656667, secret: 0x12_3456_789A)
        out["code_text"] = Data(code.text.utf8).hex
        out["code_key"] = code.key.hex
        return out
    }

    @Test func matchesVectors() throws {
        let made = try Self.make()
        if ProcessInfo.processInfo.environment["BUBBLE_WRITE_VECTORS"] != nil {
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try e.encode(made).write(to: Self.file)
        }
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: Self.file)) == made)
    }
}

extension Data { var hex: String { map { String(format: "%02x", $0) }.joined() } }
