import Foundation
import Testing
@testable import BubbleKit

@Suite struct VideoTests {
    func frame(_ n: Int, seed: Int = 1) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8 &+ seed) }) }
    func packets(_ id: UInt32, key: Bool = false, size: Int = 5000, fec: Double = 0.2) -> [Data] {
        VideoPacket.split(frame(size, seed: Int(id)), id: id, keyframe: key, captureMs: id * 8, redundancy: fec)
    }
    func feed(_ a: inout VideoAssembler, _ p: [Data]) -> [UInt32] { p.flatMap { a.receive($0) }.map(\.id) }

    @Test(arguments: [1, 1183, 1184, 1185, 180 * 1184, 180 * 1184 + 1, 500_000])
    func roundTripShuffledWithLoss(size: Int) {
        let p = packets(0, key: true, size: size)
        #expect(p.allSatisfy { $0.count + MediaSealer.overhead + 48 <= 1280 })
        var a = VideoAssembler()
        // Drop one packet from each block, then shuffle.
        var dropped = Set<UInt8>()
        let kept = p.filter { !dropped.insert($0[6]).inserted }.shuffled()
        let out = kept.flatMap { a.receive($0) }
        #expect(out.count == 1)
        #expect(out.first?.data == frame(size, seed: 0))
        #expect(!a.needsKeyframe)
    }

    @Test func reorderedFramesComeOutInOrder() {
        var a = VideoAssembler()
        #expect(feed(&a, packets(0, key: true)) == [0])
        #expect(feed(&a, packets(2)) == [])
        #expect(feed(&a, packets(1)) == [1, 2])
        #expect(!a.needsKeyframe)
    }

    @Test func lostFrameWaitsForKeyframe() {
        var a = VideoAssembler()
        #expect(feed(&a, packets(0, key: true)) == [0])
        #expect(feed(&a, packets(2)) == [])
        #expect(!a.needsKeyframe)
        #expect(feed(&a, packets(3)) == [])
        #expect(a.needsKeyframe)
        #expect(feed(&a, packets(4)) == [])
        #expect(feed(&a, packets(5, key: true)) == [5])
        #expect(!a.needsKeyframe)
        #expect(feed(&a, packets(6)) == [6])
        #expect(feed(&a, packets(1)) == []) // stale
    }

    @Test func startsOnlyAtKeyframe() {
        var a = VideoAssembler()
        #expect(feed(&a, packets(7)) == [])
        #expect(a.needsKeyframe)
        #expect(feed(&a, packets(8, key: true)) == [8])
    }

    @Test func malformedPacketsAreIgnored() {
        var a = VideoAssembler()
        let good = packets(0, key: true)
        for i in 0..<20 { var p = good[0]; p[i] = 0xFF; _ = a.receive(p) }
        for n in 0..<24 { _ = a.receive(good[0].prefix(n)) }
        var b = VideoAssembler()
        #expect(feed(&b, good) == [0])
    }
}
