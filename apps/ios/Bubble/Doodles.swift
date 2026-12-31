import BubbleKit
import SwiftUI

/// Redraws its content a few times a second with a new seed, so that lines
/// shimmer like hand-drawn animation. Still when Reduce Motion is on.
struct Boiling<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder var content: (_ seed: Int) -> Content

    var body: some View {
        if reduceMotion {
            content(0)
        } else {
            TimelineView(.periodic(from: .now, by: 0.28)) { t in
                content(Int(t.date.timeIntervalSinceReferenceDate / 0.28) % 4)
            }
        }
    }
}

/// Any path, traced by an unsteady hand.
struct Wobbly<Base: Shape>: Shape {
    var base: Base
    var seed: Int
    var amount: CGFloat = 1.2

    func path(in rect: CGRect) -> Path {
        let source = base.path(in: rect)
        let length = max(source.boundingRect.width + source.boundingRect.height, 1)
        let steps = max(Int(length / 7), 10)
        var out = Path(), phase = Double(seed) * 1.9
        // Trace each stroke separately so that separate marks stay separate.
        for stroke in source.strokes {
            // A closed outline must end where it began, or the join shows.
            let ends = [0.0001, 1].compactMap { stroke.trimmedPath(from: 0, to: $0).currentPoint }
            let closed = ends.count == 2 && hypot(ends[0].x - ends[1].x, ends[0].y - ends[1].y) < 1
            func wobble(_ i: Int) -> CGVector {
                let a = Double(i) * 0.9 + phase
                return CGVector(dx: amount * CGFloat(sin(a) * 0.6 + sin(a * 2.3 + 1) * 0.4),
                                dy: amount * CGFloat(cos(a * 1.1) * 0.6 + sin(a * 1.7 + 2) * 0.4))
            }
            let points = (0...steps).compactMap { i -> CGPoint? in
                let f = min(max(CGFloat(i) / CGFloat(steps), 0.0001), 1)
                guard let p = stroke.trimmedPath(from: 0, to: f).currentPoint else { return nil }
                let w = wobble(i), start = wobble(0)
                let back = closed ? max(0, (f - 0.85) / 0.15) : 0
                return CGPoint(x: p.x + w.dx + (start.dx - w.dx) * back, y: p.y + w.dy + (start.dy - w.dy) * back)
            }
            guard let first = points.first else { continue }
            out.move(to: first)
            for (a, b) in zip(points, points.dropFirst()) {
                out.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
            }
            if let last = points.last { out.addLine(to: last) }
            phase += 2.1
        }
        return out
    }
}

private extension Path {
    var strokes: [Path] {
        var all: [Path] = [], current = Path()
        forEach { e in
            switch e {
            case .move(let p):
                if !current.isEmpty { all.append(current) }
                current = Path(); current.move(to: p)
            case .line(let p): current.addLine(to: p)
            case .quadCurve(let p, let c): current.addQuadCurve(to: p, control: c)
            case .curve(let p, let a, let b): current.addCurve(to: p, control1: a, control2: b)
            case .closeSubpath: current.closeSubpath()
            }
        }
        if !current.isEmpty { all.append(current) }
        return all
    }
}

struct MarkerLine: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: r.midY + 1))
            p.addQuadCurve(to: CGPoint(x: r.midX, y: r.midY), control: CGPoint(x: r.width * 0.25, y: r.minY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.midY - 1), control: CGPoint(x: r.width * 0.75, y: r.maxY))
        }
    }
}

extension View {
    /// The yellow marker stroke under an important word.
    func marked() -> some View {
        padding(.bottom, 5).overlay(alignment: .bottom) {
            Boiling { seed in
                Wobbly(base: MarkerLine(), seed: seed, amount: 0.7)
                    .stroke(Theme.yellow, style: .init(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            .frame(height: 8).padding(.horizontal, -3).accessibilityHidden(true)
        }
    }
}

/// A computer with a face: awake when it can be reached, asleep when not.
struct ComputerFace: View {
    enum Mood { case awake, asleep, looking }
    let system: ComputerSystem
    let mood: Mood

    var body: some View {
        Boiling { seed in
            Canvas { g, size in
                let u = size.height / 100 // designed in a 130 x 100 box
                func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                    CGRect(x: x * u, y: y * u, width: w * u, height: h * u)
                }
                func ink(_ s: some Shape, in r: CGRect, _ width: CGFloat = 3.2, wobble: CGFloat = 1.1) {
                    g.stroke(Wobbly(base: s, seed: seed, amount: wobble * u).path(in: r), with: .color(Theme.ink),
                             style: .init(lineWidth: width * u, lineCap: .round, lineJoin: .round))
                }
                let body: CGRect
                if system == .mac {
                    body = box(12, 38, 106, 54)
                    ink(RoundedRectangle(cornerRadius: 17 * u), in: body)
                    ink(Line(), in: box(32, 98, 14, 0)); ink(Line(), in: box(84, 98, 14, 0))
                } else {
                    body = box(6, 14, 98, 66)
                    ink(RoundedRectangle(cornerRadius: 11 * u), in: body)
                    ink(Line(), in: box(55, 81, 0, 13), wobble: 0.5); ink(Line(), in: box(34, 97, 42, 0))
                }
                let cx = body.midX, cy = body.midY - 3 * u, gap = 17 * u
                let glance: CGFloat = mood == .looking ? (seed % 4 < 2 ? -5 : 5) * u : 0
                for side in [-1.0, 1.0] {
                    let x = cx + side * gap
                    if mood == .asleep {
                        ink(Arc(), in: CGRect(x: x - 6 * u, y: cy - 1 * u, width: 12 * u, height: 5 * u), 3, wobble: 0.4)
                    } else {
                        g.fill(Path(ellipseIn: CGRect(x: x - 3.6 * u + glance, y: cy - 5 * u, width: 7.2 * u, height: 9.5 * u)), with: .color(Theme.ink))
                    }
                    if mood == .awake {
                        g.fill(Path(ellipseIn: CGRect(x: x + side * 11 * u - 5 * u, y: cy + 6 * u, width: 10 * u, height: 5.5 * u)), with: .color(Theme.pink))
                    }
                }
                switch mood {
                case .awake: ink(Arc(), in: CGRect(x: cx - 8 * u, y: cy + 8 * u, width: 16 * u, height: 8 * u), 3, wobble: 0.4)
                case .asleep: ink(Circle(), in: CGRect(x: cx - 2.5 * u, y: cy + 10 * u, width: 5 * u, height: 5 * u), 2.4, wobble: 0.3)
                case .looking: ink(Line(), in: CGRect(x: cx - 5 * u, y: cy + 12 * u, width: 10 * u, height: 0), 3, wobble: 0.4)
                }
                if mood == .asleep {
                    let x: CGFloat = system == .mac ? 108 : 109, y: CGFloat = system == .mac ? 22 : 15
                    ink(Zed(), in: box(x, y, 9, 9), 2.6, wobble: 0.5)
                    ink(Zed(), in: box(x + 11, y - 12, 6, 6), 2.2, wobble: 0.4)
                }
            }
        }
        .aspectRatio(1.32, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// Bubbles drifting beside the headline.
struct BubbleDoodle: View {
    var body: some View {
        Boiling { seed in
            ZStack(alignment: .topLeading) {
                bubble(30, seed).offset(x: 0, y: 14)
                bubble(16, seed + 1).offset(x: 34, y: 2)
                bubble(9, seed + 2).offset(x: 40, y: 27)
            }
            .frame(width: 54, height: 48, alignment: .topLeading)
        }
        .accessibilityHidden(true)
    }

    private func bubble(_ d: CGFloat, _ seed: Int) -> some View {
        ZStack {
            Wobbly(base: Circle(), seed: seed, amount: 0.8)
                .stroke(Theme.ink, style: .init(lineWidth: 2.4, lineCap: .round))
            Circle().trim(from: 0.55, to: 0.68)
                .stroke(Theme.yellow, style: .init(lineWidth: 2.4, lineCap: .round)).padding(d * 0.2)
        }
        .frame(width: d, height: d)
    }
}

private struct Line: Shape {
    func path(in r: CGRect) -> Path { Path { $0.move(to: r.origin); $0.addLine(to: CGPoint(x: r.maxX, y: r.maxY)) } }
}
private struct Arc: Shape {
    func path(in r: CGRect) -> Path {
        Path { $0.move(to: r.origin); $0.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.midX, y: r.maxY + r.height)) }
    }
}
private struct Zed: Shape {
    func path(in r: CGRect) -> Path {
        Path { $0.addLines([r.origin, CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]) }
    }
}
