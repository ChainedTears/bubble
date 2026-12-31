import BubbleKit
import SwiftUI
import UIKit

/// A touch surface that reports trackpad events. Uses every touch sample the
/// screen delivers, not one per frame, so fast curves stay smooth.
struct TrackpadView: UIViewRepresentable {
    var settings: TrackpadEngine.Settings
    /// Read out by VoiceOver, and by the UI tests.
    var status = ""
    var grabbing = false
    var onEvent: (TrackpadEngine.Event) -> Void

    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        view.engine.settings = settings
        view.engine.grabbing = grabbing
        view.onEvent = onEvent
        view.accessibilityValue = status
    }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.stop() }

    final class Surface: UIView {
        var engine = TrackpadEngine()
        var onEvent: (TrackpadEngine.Event) -> Void = { _ in }
        private var ids: [ObjectIdentifier: Int] = [:]
        private var nextID = 0
        private var link: CADisplayLink?
        private var momentum = CGVector.zero
        private var lastFrame = 0.0
        private var watchedSince = 0.0
        private var smoothFrames = 0
        private let haptic = UIImpactFeedbackGenerator(style: .medium)

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            isAccessibilityElement = true
            accessibilityLabel = "Trackpad"
            accessibilityTraits = .allowsDirectInteraction
            addGestureRecognizer(TouchReader(surface: self))
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        fileprivate func began(_ touches: Set<UITouch>) {
            momentum = .zero // touching stops a gliding scroll
            for t in touches {
                nextID += 1
                ids[ObjectIdentifier(t)] = nextID
                send(engine.began(nextID, at: t.preciseLocation(in: self), time: t.timestamp))
            }
            // A touch reported late has more waiting behind it, so its hold is
            // timed from now instead.
            let now = CACurrentMediaTime(), began = touches.map(\.timestamp).max() ?? now
            watchedSince = now - began > 0.1 ? now : began
            haptic.prepare()
            updateLink()
        }

        fileprivate func moved(_ touches: Set<UITouch>, _ event: UIEvent) {
            let samples = touches.flatMap { t in
                (event.coalescedTouches(for: t) ?? [t]).map { (ids[ObjectIdentifier(t)], $0) }
            }
            for (id, s) in samples.sorted(by: { $0.1.timestamp < $1.1.timestamp }) {
                if let id { send(engine.moved(id, to: s.preciseLocation(in: self), time: s.timestamp)) }
            }
            updateLink()
        }

        fileprivate func ended(_ touches: Set<UITouch>) {
            for t in touches {
                if let id = ids.removeValue(forKey: ObjectIdentifier(t)) { send(engine.ended(id, time: t.timestamp)) }
            }
            updateLink()
        }

        fileprivate func cancelled() {
            ids = [:]
            send(engine.cancelled())
            updateLink()
        }

        func stop() {
            send(engine.cancelled())
            link?.invalidate()
            link = nil
        }

        private func send(_ events: [TrackpadEngine.Event]) {
            for e in events {
                if case .scrollEnded(let v) = e, hypot(v.dx, v.dy) > 60 { momentum = v }
                onEvent(e)
            }
        }

        /// Runs only while a hold may become a drag, or a scroll is gliding.
        private func updateLink() {
            let needed = engine.holdDeadline != nil || momentum != .zero
            if needed, link == nil {
                let l = CADisplayLink(target: self, selector: #selector(frame(_:)))
                l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                l.add(to: .main, forMode: .common)
                lastFrame = CACurrentMediaTime()
                link = l
            } else if !needed {
                link?.invalidate()
                link = nil
            }
        }

        @objc private func frame(_ l: CADisplayLink) {
            let now = CACurrentMediaTime(), gap = now - lastFrame, dt = min(gap, 0.05)
            lastFrame = now
            // After a hitch the finger may have moved without us knowing yet;
            // a few smooth frames give that time to arrive.
            smoothFrames = gap > 0.1 ? 0 : smoothFrames + 1
            let sure = smoothFrames >= 3 && now - watchedSince >= TrackpadEngine.holdTime
            let drag = sure ? engine.tick(time: now) : []
            if !drag.isEmpty { haptic.impactOccurred(); send(drag) }
            if momentum != .zero {
                onEvent(.scroll(CGVector(dx: momentum.dx * dt, dy: momentum.dy * dt)))
                let decay = exp(-dt / 0.325) // UIScrollView's normal deceleration
                momentum.dx *= decay
                momentum.dy *= decay
                if hypot(momentum.dx, momentum.dy) < 8 { momentum = .zero }
            }
            updateLink()
        }
    }
}

/// Hands every touch to the surface. A plain view loses touches to other
/// recognizers (SwiftUI cancels one finger of a two-finger tap); claiming them
/// here at touchdown prevents that.
private final class TouchReader: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var surface: TrackpadView.Surface?
    private var down: Set<UITouch> = []

    init(surface: TrackpadView.Surface) {
        self.surface = surface
        super.init(target: nil, action: nil)
        delegate = self
        cancelsTouchesInView = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        down.formUnion(touches)
        surface?.began(touches)
        state = state == .possible ? .began : .changed
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        surface?.moved(touches, event)
        state = .changed
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        down.subtract(touches)
        surface?.ended(touches)
        state = down.isEmpty ? .ended : .changed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        surface?.cancelled()
        state = .cancelled
    }
    override func reset() {
        super.reset()
        down = []
    }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }
}
