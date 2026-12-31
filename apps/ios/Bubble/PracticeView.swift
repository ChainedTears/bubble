import BubbleKit
import SwiftUI

/// A stand-in desktop for getting the trackpad to feel right without a computer.
struct PracticeView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var desk = Desk()
    @State private var showTuning = false

    var body: some View {
        @Bindable var store = store
        SessionLayout { size in
            DeskView(desk: desk).onChange(of: size, initial: true) { desk.resize(to: size) }
        } pad: { separate in
            ZStack {
                if separate {
                    RoundedRectangle(cornerRadius: 28).fill(Theme.card)
                        .strokeBorder(Theme.line, lineWidth: 1.5).padding(12)
                }
                TrackpadView(settings: store.settings.trackpad, status: desk.status) { desk.handle($0) }
            }
        }
        .background(Theme.paper)
        .overlay(alignment: .bottom) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                    Button("Adjust feel", systemImage: "slider.horizontal.3") { showTuning = true }
                }
                .labelStyle(.iconOnly).font(.title3).controlSize(.large).buttonStyle(.glass)
                .buttonBorderShape(.circle)
            }
            .padding(.bottom, 26)
        }
        .ignoresSafeArea()
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showTuning) {
            Form { TrackpadSettings(settings: $store.settings.trackpad) }.paperForm()
                .presentationDetents([.medium]).presentationBackgroundInteraction(.enabled)
        }
    }
}

@MainActor @Observable
final class Desk {
    private(set) var size = CGSize.zero
    private(set) var pointer = CGPoint.zero
    private(set) var window = CGRect.zero
    private(set) var scroll = CGVector.zero
    private(set) var dragging = false
    private(set) var hint = "Move with one finger"
    private(set) var clicks: [(id: Int, at: CGPoint, right: Bool)] = []
    private var clickCount = 0
    var status: String { "\(hint), pointer \(Int(pointer.x)) \(Int(pointer.y)), window \(Int(window.minX)) \(Int(window.minY))" }

    func resize(to new: CGSize) {
        guard new.width > 0, new != size else { return }
        size = new
        pointer = CGPoint(x: new.width / 2, y: new.height / 2)
        let w = min(300, new.width * 0.7)
        window = CGRect(x: (new.width - w) / 2, y: new.height * 0.2, width: w, height: w * 0.62)
    }

    func handle(_ event: TrackpadEngine.Event) {
        switch event {
        case .move(let d):
            let old = pointer
            pointer.x = min(max(pointer.x + d.dx, 0), size.width - 1)
            pointer.y = min(max(pointer.y + d.dy, 0), size.height - 1)
            if dragging { window = window.offsetBy(dx: pointer.x - old.x, dy: pointer.y - old.y) }
            else { hint = "Move" }
        case .scroll(let d):
            scroll.dx += d.dx; scroll.dy += d.dy
            hint = "Scroll"
        case .scrollEnded: break
        case .click(let b):
            hint = b == .left ? "Click" : b == .right ? "Right click" : "Middle click"
            clickCount += 1
            let id = clickCount
            withAnimation(.easeOut(duration: 0.45)) { clicks.append((id, pointer, b != .left)) }
            Task { try? await Task.sleep(for: .seconds(0.5)); clicks.removeAll { $0.id == id } }
        case .button(_, let down):
            dragging = down && window.contains(pointer)
            hint = down ? "Drag" : "Drop"
        }
    }
}

private struct DeskView: View {
    let desk: Desk

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { g, size in
                let step = 34.0
                let ox = desk.scroll.dx.truncatingRemainder(dividingBy: step), oy = desk.scroll.dy.truncatingRemainder(dividingBy: step)
                for x in stride(from: ox - step, through: size.width + step, by: step) {
                    for y in stride(from: oy - step, through: size.height + step, by: step) {
                        g.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 2.5, height: 2.5)), with: .color(Theme.ink.opacity(0.18)))
                    }
                }
            }
            VStack(spacing: 8) {
                Text(desk.hint).font(Theme.serif(26)).contentTransition(.opacity)
                Text("Tap to click. Two fingers to scroll or right click.\nHold, then move, to drag this window.")
                    .font(Theme.sans(14, relativeTo: .footnote)).foregroundStyle(Theme.mute).multilineTextAlignment(.center)
            }
            .padding()
            .frame(width: desk.window.width, height: desk.window.height)
            .background {
                Boiling { seed in
                    let edge = Wobbly(base: RoundedRectangle(cornerRadius: 20), seed: seed, amount: 1)
                    ZStack { edge.fill(Theme.card); edge.stroke(Theme.ink, style: .init(lineWidth: 2.4, lineJoin: .round)) }
                }
            }
            .scaleEffect(desk.dragging ? 1.03 : 1).animation(.snappy(duration: 0.2), value: desk.dragging)
            .offset(x: desk.window.minX, y: desk.window.minY)

            ForEach(desk.clicks, id: \.id) { c in
                Circle().stroke(c.right ? Theme.pink : Theme.yellow, lineWidth: 4).frame(width: 44, height: 44)
                    .offset(x: c.at.x - 22, y: c.at.y - 22)
                    .transition(.asymmetric(insertion: .scale(scale: 0.2), removal: .opacity))
            }
            Pointer().fill(.white).stroke(.black, style: .init(lineWidth: 1.5, lineJoin: .round))
                .frame(width: 15, height: 22).shadow(radius: 3, y: 1)
                .offset(x: desk.pointer.x, y: desk.pointer.y)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// An arrow whose tip is at the origin.
private struct Pointer: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.addLines([(0, 0), (0, 0.80), (0.27, 0.62), (0.45, 1), (0.64, 0.93), (0.46, 0.56), (0.80, 0.55)].map {
                CGPoint(x: $0.0 * r.width, y: $0.1 * r.height)
            })
            p.closeSubpath()
        }
    }
}
