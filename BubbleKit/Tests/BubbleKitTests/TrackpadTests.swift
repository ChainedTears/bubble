import CoreGraphics
import Testing
@testable import BubbleKit

@Suite struct TrackpadTests {
    /// Slides one finger right at `speed` pt/s in 120 Hz steps; returns pointer travel per point.
    func travel(speed: Double, settings: TrackpadEngine.Settings = .init(), drag: Bool = false) -> Double {
        var e = TrackpadEngine(settings: settings), x = 0.0, t = 0.0, total = 0.0
        _ = e.began(1, at: .zero, time: 0)
        if drag { t = 0.4; _ = e.tick(time: t) }
        for _ in 0..<120 {
            t += 1 / 120; x += speed / 120
            for case .move(let d) in e.moved(1, to: CGPoint(x: x, y: 0), time: t) { total += d.dx }
        }
        return total / x
    }

    @Test func accelerationIsMonotonicAndSlowIsPrecise() {
        let gains = [20, 100, 300, 600, 1000, 3000].map { travel(speed: $0) }
        #expect(zip(gains, gains.dropFirst()).allSatisfy { $1 > $0 - 1e-9 }, "\(gains)")
        // Fast swipes gain something, but never more than half again.
        #expect(gains[5] > 1.3 * gains[0])
        #expect(gains[5] <= 1.5 * gains[0] + 1e-9)
        var linear = TrackpadEngine.Settings(); linear.acceleration = 0
        #expect(abs(travel(speed: 30, settings: linear) - travel(speed: 2000, settings: linear)) < 0.001)
    }

    @Test func dragIsLinearAndNeverMoreSensitiveThanMoving() {
        let speeds = [20.0, 100, 300, 600, 1000, 3000]
        let drags = speeds.map { travel(speed: $0, drag: true) }
        #expect(drags.allSatisfy { abs($0 - drags[0]) < 1e-9 })
        for (s, d) in zip(speeds, drags) { #expect(d <= travel(speed: s) + 1e-9) }
    }

    @Test func taps() {
        for (n, button) in [(1, TrackpadEngine.Button.left), (2, .right), (3, .middle)] {
            var e = TrackpadEngine(), out: [TrackpadEngine.Event] = []
            for i in 0..<n { out += e.began(i, at: CGPoint(x: i * 40, y: 0), time: Double(i) * 0.01) }
            for i in 0..<n { out += e.ended(i, time: 0.1 + Double(i) * 0.01) }
            #expect(out == [.click(button)])
        }
    }

    @Test func slowPressOrSwipeIsNotAClick() {
        var e = TrackpadEngine()
        _ = e.began(1, at: .zero, time: 0)
        #expect(e.ended(1, time: 0.3) == [])
        _ = e.began(1, at: .zero, time: 1)
        _ = e.moved(1, to: CGPoint(x: 30, y: 0), time: 1.05)
        #expect(e.ended(1, time: 1.1) == [])
    }

    @Test func holdThenMoveDrags() {
        var e = TrackpadEngine()
        _ = e.began(1, at: .zero, time: 0)
        #expect(e.tick(time: 0.2) == [])
        #expect(e.tick(time: 0.36) == [.button(.left, down: true)])
        #expect(e.tick(time: 0.5) == [])
        #expect(e.moved(1, to: CGPoint(x: 5, y: 0), time: 0.6).count == 1)
        #expect(e.ended(1, time: 0.7) == [.button(.left, down: false)])
    }

    @Test func movingCancelsHoldAndCancelReleasesButton() {
        var e = TrackpadEngine()
        _ = e.began(1, at: .zero, time: 0)
        _ = e.moved(1, to: CGPoint(x: 5, y: 0), time: 0.1)
        #expect(e.holdDeadline == nil)
        _ = e.ended(1, time: 0.5)
        _ = e.began(1, at: .zero, time: 1)
        _ = e.tick(time: 2)
        #expect(e.cancelled() == [.button(.left, down: false)])
        #expect(e.cancelled() == [])
    }

    @Test func twoFingerScrollFollowsHandAndLeavesPointerAlone() {
        var e = TrackpadEngine(), out: [TrackpadEngine.Event] = []
        out += e.began(1, at: .zero, time: 0) + e.began(2, at: CGPoint(x: 40, y: 0), time: 0)
        for i in 1...12 {
            let t = Double(i) / 120, y = Double(i) * 5
            out += e.moved(1, to: CGPoint(x: 0, y: y), time: t) + e.moved(2, to: CGPoint(x: 40, y: y), time: t)
        }
        var total = 0.0
        for case .scroll(let d) in out { total += d.dy }
        #expect(abs(total - 60) < 0.001)
        guard case .scrollEnded(let v)? = e.ended(1, time: 0.1).first else { Issue.record("no scroll end"); return }
        #expect(v.dy > 400 && v.dy < 800)
        #expect(e.moved(2, to: CGPoint(x: 90, y: 90), time: 0.12) == [])
        #expect(e.ended(2, time: 0.13) == [])
        #expect(!out.contains { if case .move = $0 { true } else { false } })
    }

    @Test func grabbingDragsAtOnceAndLetsGo() {
        var e = TrackpadEngine()
        e.grabbing = true
        _ = e.began(1, at: .zero, time: 0)
        #expect(e.moved(1, to: CGPoint(x: 3, y: 0), time: 0.01) == [])
        #expect(e.moved(1, to: CGPoint(x: 10, y: 0), time: 0.02).first == .button(.left, down: true))
        e.grabbing = false // the key let go first: the drag still ends properly
        #expect(e.moved(1, to: CGPoint(x: 20, y: 0), time: 0.03).count == 1)
        #expect(e.ended(1, time: 0.1) == [.button(.left, down: false)])

        e.grabbing = true
        _ = e.began(1, at: .zero, time: 1); _ = e.began(2, at: CGPoint(x: 40, y: 0), time: 1.01)
        _ = e.moved(1, to: CGPoint(x: 12, y: 0), time: 1.02)
        #expect(e.cancelled() == [.button(.right, down: false)])
        _ = e.began(1, at: .zero, time: 2) // a tap is still a click
        #expect(e.ended(1, time: 2.05) == [.click(.left)])
    }
}
