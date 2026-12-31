import CoreMedia
import CryptoKit
import Foundation
import Testing
@testable import BubbleKit

/// The phone's real client against `bubble-host demo`; run by hosts/linux/demo-test.sh.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BUBBLE_LINUX_INVITE"] != nil))
struct LinuxHostTests {
    @Test func wholeSession() async throws {
        let link = try #require(ProcessInfo.processInfo.environment["BUBBLE_LINUX_INVITE"].flatMap(URL.init(string:)))
        let invite = try #require(PairingInvite(url: link))
        #expect(invite.name == "Demo Linux" && invite.system == "linux")
        var target = ClientSession.Target(addresses: invite.addresses, port: invite.port, hostKey: invite.hostKey)
        let me = Key()
        await #expect(throws: (any Error).self) { try await ClientSession.connect(to: target, identity: me, name: "stranger") }
        // The typed code leads to the same place as the link, and only introduces us.
        let code = try #require(ProcessInfo.processInfo.environment["BUBBLE_LINUX_CODE"].flatMap { TypedCode($0) })
        let found = try await ClientSession.find(code, port: invite.port)
        #expect(found == invite)
        try await ClientSession.pair(with: found, identity: me, name: "Test Phone")

        for round in ["first", "again"] {
            let c = try await ClientSession.connect(to: target, identity: me, name: "Test Phone")
            let frames = Box([VideoFrame]()), cursors = Box([CursorUpdate]()), messages = Box([ControlMessage]()), closed = Box(false)
            var h = ClientSession.Handlers()
            h.frame = { f in frames.with { $0.append(f) } }
            h.cursor = { u in cursors.with { $0.append(u) } }
            h.message = { m in messages.with { $0.append(m) } }
            h.closed = { closed.with { $0 = true } }
            c.start(.init(width: 1398, height: 2034, scale: 2, frameRate: 120, bitrate: 40_000_000, codec: .hevc), handlers: h)
            #expect(await eventually { messages.with { $0.count } >= 2 })
            #expect(messages.with { $0.first } == .started(width: 1398, height: 2034, scale: 2, codec: .hevc))
            #expect(messages.with { $0.last } == .cursorImage(png: Data(repeating: 7, count: 200_000), width: 24, height: 24, hotX: 1, hotY: 2))
            for _ in 0..<100 { c.move(dx: 1, dy: -0.5); try await Task.sleep(for: .milliseconds(5)) }
            c.button(.left, down: true); c.button(.left, down: false)
            c.send(.text(text: "héllo 🫧")); c.send(.key(usage: 0x28, down: true))
            #expect(await eventually { cursors.with { $0.last?.appliedX } == 100 })
            #expect(cursors.with { $0.last?.appliedY } == -50)
            _ = await eventually(24) { frames.with { $0.last?.captureMs } == 2399 }
            let got = frames.with { $0 }
            let d = c.delivery
            // Wi-Fi drops packets for up to a second as it wakes from idle.
            print("LINUX \(round): \(got.count) of 2400 frames, \(d.sent - d.received) of \(d.sent) packets lost")
            // So that is reported above, and the steady part is what's judged:
            // of the 2150 frames after the first two seconds, 1% may go missing.
            let steady = got.filter { $0.captureMs >= 250 }.count
            print("LINUX \(round): \(steady) of 2150 after the first two seconds")
            #expect(steady >= 2128)
            for f in got { #expect(f.data.count == (f.keyframe ? 400_000 : 42_000) && f.data[100] == UInt8(truncatingIfNeeded: 1300 ^ Int(f.captureMs))) }
            c.end()
            #expect(await eventually { closed.with { $0 } })
            target.secret = invite.secret
            await #expect(throws: (any Error).self, "used code") { try await ClientSession.connect(to: target, identity: Key(), name: "x") }
            target.secret = nil
        }
    }
}

/// Everything besides the screen, against the real host in a throwaway desktop
/// session on Linux; run by hosts/linux/extras-test.sh, which checks the other end.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BUBBLE_EXTRAS_LINK"] != nil))
struct LinuxExtrasTests {
    @Test func everything() async throws {
        let link = try #require(ProcessInfo.processInfo.environment["BUBBLE_EXTRAS_LINK"].flatMap(URL.init(string:)))
        let i = try #require(PairingInvite(url: link))
        let c = try await ClientSession.connect(to: .init(addresses: i.addresses, port: i.port, hostKey: i.hostKey, secret: i.secret), identity: Key(), name: "Test Phone")
        let folder = URL.temporaryDirectory.appending(path: "bubble-extras-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let messages = Box([ControlMessage]()), heard = Box([Float]()), lost = Box(0), ended = Box([String]())
        let decoder = Box(try #require(OpusDecoder(channels: 2)))
        let files = FileTransfers(folder: folder.appending(path: "in"), send: { c.send($0) }, changed: { p in if p.state != .moving { ended.with { $0.append("\(p.state) \(p.name)") } } })
        let time = Date(), encoderBox = Box<VideoEncoder?>(nil)
        var h = ClientSession.Handlers()
        h.sound = { f in
            if f == nil { lost.with { $0 += 1 } }
            decoder.with { $0.decode(f) { s in heard.with { $0 += Array(s) } } }
        }
        h.message = { m in
            if files.received(m) { return }
            if m == .cameraKeyframe { encoderBox.with { $0?.requestKeyframe() } }
            messages.with { $0.append(m) }
        }
        c.start(.init(width: 1398, height: 2034, scale: 2, frameRate: 60, bitrate: 20_000_000, codec: .hevc), handlers: h)
        #expect(await eventually(20) { messages.with { $0.contains { if case .abilities = $0 { true } else { false } } } })
        print("EXTRAS ready after \(String(format: "%.1f", Date().timeIntervalSince(time))) s")
        for m in [ControlMessage.sound(on: true), .microphone(on: true), .camera(on: true)] { c.send(m) }

        let sender = Task.detached {
            let mic = OpusEncoder(channels: 1, bitrate: 48000)!
            let r = StreamRequest(width: 1280, height: 720, scale: 1, frameRate: 30, bitrate: 4_000_000, codec: .h264)
            let e = VideoEncoder(width: 1280, height: 720, request: r) { d, key, ms in c.sendCamera(d, keyframe: key, captureMs: ms) }!
            encoderBox.with { $0 = e }
            var pool: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool)
            let image = pool!, start = DispatchTime.now().uptimeNanoseconds
            // Left half red, right half blue.
            CVPixelBufferLockBaseAddress(image, [])
            let base = CVPixelBufferGetBaseAddress(image)!, row = CVPixelBufferGetBytesPerRow(image)
            for y in 0..<720 { for x in 0..<1280 { base.storeBytes(of: x < 640 ? UInt32(0xFFFF0000) : 0xFF0000FF, toByteOffset: y * row + x * 4, as: UInt32.self) } }
            CVPixelBufferUnlockBaseAddress(image, [])
            var n = 0
            while !Task.isCancelled {
                let tone = (0..<480).map { 0.4 * sin(Float((n * 480 + $0) % 48000) * 2 * .pi * 440 / 48000) }
                for p in tone.withUnsafeBufferPointer({ mic.encode($0) }) { c.sendMicrophone(p) }
                if n % 3 == 0 { e.encode(image, at: CMClock.hostTimeClock.time) }
                if n % 5 == 0 {
                    var g = GamepadState()
                    g.set(.a, n / 50 % 2 == 0); g.set(.up, true); g.leftX = 12345; g.rightTrigger = 200
                    c.sendGamepad(g)
                }
                n += 1
                let next = start + UInt64(n) * 10_000_000, now = DispatchTime.now().uptimeNanoseconds
                if next > now { try? await Task.sleep(nanoseconds: next - now) }
            }
        }
        c.send(.clipboard(text: "from the phone 🫧"))
        let file = folder.appending(path: "big photo.bin")
        try Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 10) }).write(to: file)
        files.send(file)

        #expect(await eventually(45) { messages.with { $0.contains(.clipboard(text: "from linux ✓")) } }, "clipboard from the computer")
        #expect(await eventually(20) { ended.with { $0.count } == 2 })
        #expect(ended.with { Set($0) } == ["done big photo.bin", "done to phone.txt"])
        #expect((try? String(contentsOf: folder.appending(path: "in/to phone.txt"), encoding: .utf8)) == "hello phone\n")
        try? await Task.sleep(for: .seconds(6))
        let left = heard.with { h in stride(from: 0, to: h.count, by: 2).map { h[$0] } }.drop { abs($0) < 0.01 }
        let mid = Array(left.dropFirst(4800).prefix(48000))
        let crossings = zip(mid, mid.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        print("EXTRAS sound: \(left.count) samples, \(crossings) Hz, \(lost.with { $0 }) lost")
        #expect(abs(crossings - 880) < 12)
        sender.cancel()
        c.end()
        try? await Task.sleep(for: .milliseconds(300))
    }
}
