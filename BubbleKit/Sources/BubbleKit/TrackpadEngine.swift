import CoreGraphics
import Foundation

/// Turns raw touches into pointer events. Pure logic, no UIKit, so the feel
/// can be tested. Times are in seconds, distances in points.
///
/// One finger moves; tap clicks; hold still then move drags. Two fingers
/// scroll, or tap for a right click. A three-finger tap is a middle click.
public struct TrackpadEngine {
    public enum Button: Equatable, Sendable { case left, right, middle }
    public enum Event: Equatable, Sendable {
        case move(CGVector)
        case scroll(CGVector)
        /// Fingers lifted while scrolling, at this speed in points per second.
        case scrollEnded(velocity: CGVector)
        case click(Button)
        case button(Button, down: Bool)
    }

    public struct Settings: Hashable, Sendable, Codable {
        public var speed = 1.6
        /// 0 is linear; higher makes fast swipes travel further.
        public var acceleration = 1.0
        public var naturalScrolling = true
        public init() {}
    }

    static let tapTime = 0.22, tapSlop: CGFloat = 8
    public static let holdTime = 0.35

    private enum Mode { case undecided, moving, dragging, scrolling, finished }
    private struct Touch { var position: CGPoint; var time: Double }

    public var settings: Settings
    /// While a key that grabs windows is held, as Super is on Linux: one finger
    /// drags with the left button at once, and two drag with the right.
    public var grabbing = false
    private var held: Button?
    private var touches: [Int: Touch] = [:]
    private var mode = Mode.undecided
    private var startTime = 0.0
    private var fingers = 0
    private var travelled = CGVector.zero
    private var speed: CGFloat?
    private var scrollSamples: [(time: Double, delta: CGVector)] = []

    public init(settings: Settings = Settings()) { self.settings = settings }

    /// When to call `tick`, if a still finger may become a drag.
    public var holdDeadline: Double? {
        mode == .undecided && fingers == 1 && touches.count == 1 ? startTime + Self.holdTime : nil
    }

    public mutating func began(_ id: Int, at p: CGPoint, time: Double) -> [Event] {
        if touches.isEmpty {
            mode = .undecided; startTime = time; fingers = 0; travelled = .zero; scrollSamples = []
            speed = nil
        }
        touches[id] = Touch(position: p, time: time)
        fingers = max(fingers, touches.count)
        // A second finger landing just after the first still means scroll or right click.
        if touches.count == 2, mode == .moving { mode = .undecided; travelled = .zero }
        return []
    }

    public mutating func moved(_ id: Int, to p: CGPoint, time: Double) -> [Event] {
        guard let old = touches[id] else { return [] }
        touches[id] = Touch(position: p, time: time)
        // Averaging over the fingers down makes a two-finger scroll track the hand.
        let n = CGFloat(touches.count)
        var since = old.time
        var d = CGVector(dx: (p.x - old.position.x) / n, dy: (p.y - old.position.y) / n)
        if mode == .undecided {
            travelled.dx += d.dx; travelled.dy += d.dy
            // Grabbing waits a little longer, in case a second finger is on its way.
            guard hypot(travelled.dx, travelled.dy) > (touches.count == 1 && !grabbing ? 2 : 4) else { return [] }
            if grabbing, touches.count <= 2 {
                let b: Button = touches.count == 1 && fingers == 1 ? .left : .right
                mode = .dragging; held = b; speed = nil
                let g = gain(distance: hypot(travelled.dx, travelled.dy), dt: time - startTime)
                return [.button(b, down: true), .move(CGVector(dx: travelled.dx * g, dy: travelled.dy * g))]
            }
            mode = touches.count == 1 && fingers == 1 ? .moving : touches.count == 2 ? .scrolling : .finished
            // Nothing the finger did is lost, and it is timed from touchdown so
            // that a slow start isn't mistaken for a flick.
            d = travelled
            since = startTime
        } else if mode == .moving {
            travelled.dx += d.dx; travelled.dy += d.dy
        }
        switch mode {
        case .moving, .dragging:
            let g = gain(distance: hypot(d.dx, d.dy), dt: time - since)
            return [.move(CGVector(dx: d.dx * g, dy: d.dy * g))]
        case .scrolling:
            let sign: CGFloat = settings.naturalScrolling ? 1 : -1
            d = CGVector(dx: d.dx * sign, dy: d.dy * sign)
            scrollSamples.append((time, d))
            scrollSamples.removeAll { time - $0.time > 0.08 }
            return [.scroll(d)]
        case .undecided, .finished: return []
        }
    }

    public mutating func ended(_ id: Int, time: Double) -> [Event] {
        guard touches.removeValue(forKey: id) != nil else { return [] }
        defer { if touches.isEmpty { mode = .undecided } }
        switch mode {
        case .dragging:
            guard touches.isEmpty else { return [] }
            defer { held = nil }
            return [.button(held ?? .left, down: false)]
        case .scrolling:
            mode = .finished // the finger left behind must not nudge the pointer
            scrollSamples.removeAll { time - $0.time > 0.08 }
            guard let first = scrollSamples.first else { return [.scrollEnded(velocity: .zero)] }
            let span = max(time - first.time, 0.008)
            let sum = scrollSamples.reduce(CGVector.zero) { CGVector(dx: $0.dx + $1.delta.dx, dy: $0.dy + $1.delta.dy) }
            return [.scrollEnded(velocity: CGVector(dx: sum.dx / span, dy: sum.dy / span))]
        case .undecided, .moving:
            // A quick tap often slides a little, so `moving` may still be a tap.
            guard touches.isEmpty, time - startTime < Self.tapTime,
                  hypot(travelled.dx, travelled.dy) < Self.tapSlop else { return [] }
            return [.click(fingers == 1 ? .left : fingers == 2 ? .right : .middle)]
        case .finished: return []
        }
    }

    /// Begins a drag when one finger has been held still. Give haptic feedback
    /// when this returns an event.
    public mutating func tick(time: Double) -> [Event] {
        guard let deadline = holdDeadline, time >= deadline else { return [] }
        mode = .dragging
        held = .left
        speed = nil
        return [.button(.left, down: true)]
    }

    /// The system took the touches away. Never leaves a button stuck down.
    public mutating func cancelled() -> [Event] {
        let wasDragging = mode == .dragging
        touches = [:]; mode = .undecided
        defer { held = nil }
        return wasDragging ? [.button(held ?? .left, down: false)] : []
    }

    /// Slow movement stays precise and fast swipes travel a little further.
    /// Drags are linear: placing something needs predictability, not reach.
    private mutating func gain(distance: CGFloat, dt: Double) -> CGFloat {
        let dt = max(dt, 1.0 / 240)
        // Single samples are noisy, so speed is averaged over about 30 ms.
        // The first one is taken as is.
        let blend = speed.map { _ in 1 - exp(-dt / 0.03) } ?? 1
        let smoothed = (speed ?? 0) + (distance / dt - (speed ?? 0)) * blend
        speed = smoothed
        let base = settings.speed * 0.85
        guard mode != .dragging else { return base }
        let ramp = min(max((smoothed - 150) / 1350, 0), 1)
        let eased = ramp * ramp * (3 - 2 * ramp)
        return base * (1 + eased * settings.acceleration * 0.5)
    }
}
