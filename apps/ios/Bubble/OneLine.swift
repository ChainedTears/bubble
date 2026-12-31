import SwiftUI

/// The line under a computer on the first page. It is the same line that waits,
/// draws the screen, and comes back: only its shape changes.
struct OneLine: View {
    enum Pose: Equatable {
        /// Lying under a computer.
        case flat(CGRect)
        /// Handwriting running along it, like eeee.
        case loops(center: CGPoint, width: CGFloat)
        /// Around a screen, beginning and ending in the middle of its foot.
        case frame(CGRect, radius: CGFloat)
    }
    struct Move: Equatable {
        var from: Pose, to: Pose, time = 0.5
        /// How far the end of the line trails behind its beginning.
        var trail = 0.0
        var start = Date.now
    }
    static let weight = 5.0, count = 220
    let move: Move
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(paused: still && Date.now.timeIntervalSince(move.start) > move.time)) { clock in
            Canvas { g, _ in
                let now = clock.date.timeIntervalSince(move.start), p = still ? 1 : min(max(now / move.time, 0), 1)
                let clockwork = still ? 0 : clock.date.timeIntervalSinceReferenceDate
                var path = Path()
                path.addLines(Self.points(move, p, clockwork))
                g.stroke(path, with: .color(Theme.yellow), style: .init(lineWidth: Self.weight, lineCap: .round, lineJoin: .round))
            }
        }
        .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }

    static func points(_ m: Move, _ p: Double, _ t: Double) -> [CGPoint] {
        let b = points(m.to, t)
        guard p < 1 else { return b }
        return zip(points(m.from, t), b).enumerated().map { i, ab in
            let along = Double(i) / Double(count), q = min(max(p * (1 + m.trail) - m.trail * along, 0), 1)
            let e = q * q * q * (q * (q * 6 - 15) + 10)
            return CGPoint(x: ab.0.x + (ab.1.x - ab.0.x) * e, y: ab.0.y + (ab.1.y - ab.0.y) * e)
        }
    }

    static func points(_ pose: Pose, _ t: Double) -> [CGPoint] {
        switch pose {
        case .flat(let r):
            return (0...count).map { CGPoint(x: r.minX + weight / 2 + (r.width - weight) * Double($0) / Double(count), y: r.midY) }
        case .loops(let c, let w):
            return (0...count).map { i in
                let s = Double(i) / Double(count), swell = pow(sin(.pi * s), 0.8) * (15 + 2.5 * sin(t * 1.7 + s * 5))
                let a = s * 2 * .pi * 5 - t * 5.2
                return CGPoint(x: c.x + (s - 0.5) * w + swell * sin(a), y: c.y - swell * (1 - cos(a)))
            }
        case .frame(let r, let radius): return frame(r, radius)
        }
    }

    /// Evenly spaced points around a rounded rectangle, clockwise from the middle of its foot.
    static func frame(_ r: CGRect, _ radius: CGFloat) -> [CGPoint] {
        let k = max(0, min(radius, r.width / 2, r.height / 2)), w = r.width / 2 - k, h = max(0, r.height - 2 * k), arc = .pi / 2 * k
        let whole = 4 * w + 2 * h + 4 * arc
        func bend(_ cx: CGFloat, _ cy: CGFloat, _ from: Double, _ d: CGFloat) -> CGPoint {
            let a = from + Double(k > 0 ? d / k : 0)
            return CGPoint(x: cx + k * cos(a), y: cy + k * sin(a))
        }
        return (0...count).map { i in
            var d = whole * Double(i) / Double(count)
            if d <= w { return CGPoint(x: r.midX - d, y: r.maxY) }; d -= w
            if d <= arc { return bend(r.minX + k, r.maxY - k, .pi / 2, d) }; d -= arc
            if d <= h { return CGPoint(x: r.minX, y: r.maxY - k - d) }; d -= h
            if d <= arc { return bend(r.minX + k, r.minY + k, .pi, d) }; d -= arc
            if d <= 2 * w { return CGPoint(x: r.minX + k + d, y: r.minY) }; d -= 2 * w
            if d <= arc { return bend(r.maxX - k, r.minY + k, -.pi / 2, d) }; d -= arc
            if d <= h { return CGPoint(x: r.maxX, y: r.minY + k + d) }; d -= h
            if d <= arc { return bend(r.maxX - k, r.maxY - k, 0, d) }; d -= arc
            return CGPoint(x: r.maxX - k - d, y: r.maxY)
        }
    }
}

/// The computer's screen inside the line. `grow` takes it from a small drawing
/// to the whole phone, `fold` presses it flat into the line it is made of, and
/// `gather` runs the line around the edge into the corner button.
struct Framed: ViewModifier, @preconcurrency Animatable {
    var grow: Double, fold: Double, gather: Double
    let lined: Bool
    let small: CGRect, floor: CGFloat, size: CGSize
    static let radius = 18.0, edge = 2.5

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { .init(grow, .init(fold, gather)) }
        set { grow = newValue.first; fold = newValue.second.first; gather = newValue.second.second }
    }

    func body(content: Content) -> some View {
        let whole = CGRect(origin: .zero, size: size)
        func mix(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat { a + (b - a) * t }
        let w = mix(small.width, whole.width, grow), full = mix(small.height, whole.height, grow), h = max(0.5, full * (1 - fold))
        let x = mix(small.midX, whole.midX, grow), y = mix(mix(small.midY, whole.midY, grow), floor, fold)
        let r = CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h), scale = w / max(size.width, 1)
        let round = mix(Self.radius, grow > 0.999 ? 0 : 46, grow)
        return content
            .clipShape(.rect(cornerRadius: round / max(scale, 0.01)))
            .scaleEffect(x: scale, y: h / max(size.height, 1))
            .position(x: x, y: y)
            .overlay {
                if lined, gather < 1 {
                    outline(r)
                        .stroke(Theme.yellow, style: .init(lineWidth: OneLine.weight, lineCap: .round, lineJoin: .round))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }

    /// Both ends run towards the bottom right corner.
    private func outline(_ r: CGRect) -> Path {
        let inset: CGFloat = Self.edge * grow, n = OneLine.count
        let radius: CGFloat = (Self.radius + (46 - Self.radius) * grow) * (1 - fold)
        let points = OneLine.frame(r.insetBy(dx: inset, dy: min(inset, r.height / 2)), radius)
        let short: CGFloat = max(0, r.width / 2 - 47) / (2 * (r.width + r.height))
        let corner = Int(CGFloat(n) * (1 - short)), left = Int(CGFloat(n) * (1 - gather))
        let first = corner - left * corner / n
        var path = Path()
        path.addLines((first...first + left).map { points[$0 % n] })
        return path
    }
}
