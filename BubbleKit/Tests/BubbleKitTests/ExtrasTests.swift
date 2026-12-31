import Foundation
import Testing
@testable import BubbleKit

@Suite struct ExtrasTests {
    @Test func opusRoundTripKeepsTheTone() throws {
        for channels in [1, 2] {
            let e = try #require(OpusEncoder(channels: channels, bitrate: 64000 * channels)), d = try #require(OpusDecoder(channels: channels))
            let tone = (0..<48000).flatMap { i in [Float](repeating: 0.5 * sin(Float(i) * 2 * .pi * 440 / 48000), count: channels) }
            var out: [Float] = [], bytes = 0, count = 0
            // In odd-sized pieces, as a microphone delivers it.
            for start in stride(from: 0, to: tone.count, by: 1022 * channels) {
                let part = Array(tone[start..<min(start + 1022 * channels, tone.count)])
                for p in part.withUnsafeBufferPointer({ e.encode($0) }) { bytes += p.count; count += 1; d.decode(p) { out += Array($0) } }
            }
            print("OPUS \(channels): \(count) frames, \(bytes) bytes, \(out.count / channels) samples out")
            #expect(count >= 98 && out.count / channels >= 46000)
            let mid = stride(from: 20000 * channels, to: 40000 * channels, by: channels).map { out[$0] }
            let rms = sqrt(mid.reduce(0) { $0 + $1 * $1 } / Float(mid.count))
            #expect(abs(rms - 0.3535) < 0.03)
            let crossings = zip(mid, mid.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            #expect(abs(crossings - 183) <= 2) // 440 Hz for 20000 samples
        }
    }

    @Test func audioLossIsRepaired() {
        var s = AudioSender(), o = AudioOrder()
        let p = (0..<40).map { s.packet(Data([UInt8($0)])) }
        #expect(o.receive(p[0]) == [Data([0])])
        #expect(o.receive(p[2]) == [Data([1]), Data([2])])
        #expect(o.receive(p[1]) == [])
        #expect(o.receive(p[5]) == [nil, Data([4]), Data([5])])
        #expect(o.receive(p[39]) == [Data([39])])
    }

    @Test func playoutWaitsThenPlaysThenRecovers() {
        let b = PlayoutBuffer(channels: 1, milliseconds: 20)
        let chunk = [Float](repeating: 1, count: 480)
        var out = [Float](repeating: 9, count: 480)
        func write() { chunk.withUnsafeBufferPointer(b.write) }
        func read() -> Float { out.withUnsafeMutableBufferPointer { b.read(into: $0) }; return out.reduce(0, +) }
        write(); #expect(read() == 0)
        write(); #expect(read() == 480)
        #expect(read() == 480); #expect(read() == 0)
        write(); write(); #expect(read() == 0) // holds more after a hiccup
        write(); #expect(read() == 480)
        for _ in 0..<60 { write() }
        #expect(b.milliseconds <= 110)
    }

    @Test func filesBothWaysAtOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "a"), b = root.appending(path: "b"), src = root.appending(path: "src")
        for f in [a, b, src] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
        let big = Data.random(3_000_001), small = Data("hi".utf8)
        try big.write(to: src.appending(path: "big.bin")); try small.write(to: src.appending(path: "x.txt")); try Data().write(to: src.appending(path: "empty"))
        try Data("old".utf8).write(to: b.appending(path: "x.txt"))
        let toB = Box<FileTransfers?>(nil), toA = Box<FileTransfers?>(nil), done = Box([String]()), cleaned = Box(0), inFlight = Box((0, 0))
        let left = FileTransfers(folder: a, send: { m in
            if case .filePart(_, let d) = m { inFlight.with { $0.0 += d.count; $0.1 = max($0.1, $0.0) } }
            _ = toB.with { $0 }!.received(m)
        }, changed: { p in if p.state != .moving { done.with { $0.append("\(p.state) \(p.incoming) \(p.name)") } } })
        let right = FileTransfers(folder: b, send: { m in
            if case .fileAck = m { inFlight.with { $0.0 -= min($0.0, FileTransfers.part) } }
            _ = toA.with { $0 }!.received(m)
        }, changed: { p in if p.state != .moving { done.with { $0.append("\(p.state) \(p.incoming) \(p.name)") } } })
        toB.with { $0 = right }; toA.with { $0 = left }
        left.send(src.appending(path: "big.bin")) { cleaned.with { $0 += 1 } }
        left.send(src.appending(path: "x.txt")); left.send(src.appending(path: "empty"))
        right.send(src.appending(path: "big.bin"), name: "../../.evil/name")
        left.send(src.appending(path: "missing"))
        #expect(await eventually { done.with { $0.count } == 9 })
        #expect(done.with { $0.filter { $0.hasPrefix("failed") } } == ["failed false missing"])
        #expect(try Data(contentsOf: b.appending(path: "big.bin")) == big)
        #expect(try Data(contentsOf: b.appending(path: "x 2.txt")) == small)
        #expect(try Data(contentsOf: b.appending(path: "x.txt")) == Data("old".utf8))
        #expect(try Data(contentsOf: b.appending(path: "empty")).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: a.path) == ["_.._.evil_name"])
        #expect(cleaned.with { $0 } == 1)
    }
}
