import BubbleKit
import SwiftUI

/// A key kept on the screen. Its place is a share of the room there is, so it
/// stays in its corner when the phone is folded, opened or turned.
struct PlacedKey: Codable, Hashable, Identifiable {
    var id = UUID()
    var usage: UInt16
    var x: Double, y: Double

    init(usage: UInt16, x: Double, y: Double) {
        self.usage = usage; self.x = x; self.y = y
        // The same every time, for the key a computer starts out with.
        if usage == 0xE3, x == 0, y == 1 { id = UUID(uuidString: "00000000-0000-0000-0000-0000000000E3")! }
    }
}

extension PlacedKey {
    /// The Linux desktop is driven with Super, so it starts out in the corner there.
    static func defaults(_ s: Host.System) -> [PlacedKey] { s == .linux ? [PlacedKey(usage: 0xE3, x: 0, y: 1)] : [] }
}

struct KeyInfo: Identifiable {
    let usage: UInt16, name: String
    var label = "", symbol: String? = nil
    var id: UInt16 { usage }
}

enum Keys {
    /// USB HID usage of a US key, for shortcuts typed on the on-screen keyboard.
    static func usage(_ c: Character) -> UInt16? {
        if let a = c.asciiValue, (97...122).contains(a) { return UInt16(a - 97) + 0x04 }
        if let i = "1234567890".firstIndex(of: c) { return UInt16("1234567890".distance(from: "1234567890".startIndex, to: i)) + 0x1E }
        return symbols.first { $0.0 == c }?.1
    }
    private static let symbols: [(Character, UInt16)] = [
        (" ", 0x2C), ("-", 0x2D), ("=", 0x2E), ("[", 0x2F), ("]", 0x30), ("\\", 0x31), (";", 0x33), ("'", 0x34), ("`", 0x35), (",", 0x36), (".", 0x37), ("/", 0x38),
    ]

    /// Mouse buttons can be kept on the screen too, under numbers no key has.
    static func mouse(_ usage: UInt16) -> ControlMessage.Button? { [0xF001: .left, 0xF002: .right, 0xF003: .middle][usage] }

    static func all(_ system: Host.System) -> [(title: String, keys: [KeyInfo])] {
        func k(_ u: UInt16, _ name: String, _ label: String = "", _ symbol: String? = nil) -> KeyInfo { KeyInfo(usage: u, name: name, label: label, symbol: symbol) }
        let mac = system == .mac
        return [
            ("Hold these", [
                k(0xE3, mac ? "Command" : "Super", "", "command"), k(0xE0, "Control", "ctrl", mac ? "control" : nil),
                k(0xE2, mac ? "Option" : "Alt", "alt", mac ? "option" : nil), k(0xE1, "Shift", "", "shift"),
                k(0xF001, "Left click", "", "cursorarrow.click"), k(0xF002, "Right click", "", "cursorarrow.click.2"), k(0xF003, "Middle click", "", "computermouse"),
            ]),
            ("Everyday", [
                k(0x29, "Escape", "esc"), k(0x2B, "Tab", "tab"), k(0x28, "Return", "", "return"), k(0x2C, "Space", "", "space"),
                k(0x2A, "Backspace", "", "delete.left"), k(0x4C, "Delete", "del"),
                k(0x50, "Left", "", "arrow.left"), k(0x51, "Down", "", "arrow.down"), k(0x52, "Up", "", "arrow.up"), k(0x4F, "Right", "", "arrow.right"),
                k(0x4A, "Home", "home"), k(0x4D, "End", "end"), k(0x4B, "Page up", "pgup"), k(0x4E, "Page down", "pgdn"),
                k(0x46, "Print screen", "prt"), k(0x49, "Insert", "ins"), k(0x39, "Caps lock", "", "capslock"),
            ]),
            ("Letters", (0..<26).map { i in let c = String(UnicodeScalar(UInt8(65 + i))); return k(UInt16(0x04 + i), c, c) }),
            ("Numbers and symbols", "1234567890".enumerated().map { k(UInt16(0x1E + $0), String($1), String($1)) }
                + symbols.dropFirst().map { k($0.1, String($0.0), String($0.0)) }),
            ("Function", (1...12).map { k(UInt16(0x39 + $0), "F\($0)", "F\($0)") }),
        ]
    }
    static func info(_ usage: UInt16, _ system: Host.System) -> KeyInfo {
        all(system).lazy.flatMap(\.keys).first { $0.usage == usage } ?? KeyInfo(usage: usage, name: "Key", label: "?")
    }
}

struct KeyFace: View {
    let key: KeyInfo
    var body: some View {
        Group {
            if let s = key.symbol { Image(systemName: s).font(.system(size: 19, weight: .medium)) }
            else { Text(key.label).font(Theme.sans(key.label.count > 3 ? 13 : key.label.count > 1 ? 15 : 20).weight(.medium)) }
        }
        .lineLimit(1).minimumScaleFactor(0.7)
    }
}

/// The keys on the screen. Down when touched and up when let go, each on its
/// own, so one can be held while another finger moves the pointer.
struct KeyLayer: View {
    let session: SessionController
    @Binding var keys: [PlacedKey]
    let editing: Bool
    static let size = 54.0, margin = 20.0
    @State private var down: Set<UUID> = []
    @State private var dragging: (id: UUID, from: CGPoint)?
    /// The keys move up with the keyboard, so that they work together.
    @State private var keyboard = 0.0

    var body: some View {
        GeometryReader { geo in
            let room = CGRect(x: 0, y: 0, width: geo.size.width, height: geo.size.height - keyboard).insetBy(dx: Self.margin + Self.size / 2, dy: Self.margin + Self.size / 2)
            // Neighbours melt together.
            GlassEffectContainer(spacing: 14) {
                ZStack {
                    ForEach(keys) { k in
                        let info = Keys.info(k.usage, session.system), held = down.contains(k.id)
                        KeyFace(key: info)
                            .foregroundStyle(held ? AnyShapeStyle(.black) : AnyShapeStyle(.primary))
                            .frame(width: Self.size, height: Self.size)
                            .glassEffect(.regular.tint(held ? Theme.yellow : nil), in: .circle)
                            .overlay {
                                if !editing {
                                    KeyTouch(name: info.name) { on in
                                        withAnimation(.spring(duration: 0.22, bounce: 0.5)) { if on { down.insert(k.id) } else { down.remove(k.id) } }
                                        session.press(k.usage, down: on)
                                    }
                                }
                            }
                            .scaleEffect(held ? 1.14 : dragging?.id == k.id ? 1.2 : 1)
                            .modifier(Jiggle(on: editing, seed: k.usage))
                            .position(x: room.minX + k.x * room.width, y: room.minY + k.y * room.height)
                            .gesture(drag(k, in: room), isEnabled: editing)
                            .transition(.scale(scale: 0.2).combined(with: .opacity))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            // Apart from the glass, which would cover them.
            if editing {
                ForEach(keys) { k in
                    let name = Keys.info(k.usage, session.system).name
                    Button("Remove \(name)", systemImage: "minus") { withAnimation(.bouncy) { keys.removeAll { $0.id == k.id } } }
                        .labelStyle(.iconOnly).font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.paper)
                        .frame(width: 24, height: 24).background(Theme.ink, in: .circle).contentShape(.circle.inset(by: -8))
                        .modifier(Jiggle(on: true, seed: k.usage))
                        .position(x: room.minX + k.x * room.width - 20, y: room.minY + k.y * room.height - 20)
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { n in
            guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let w = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
            let r = w.convert(end, from: nil)
            // A strip with nothing in it, or a floating keyboard, needs no room.
            let up = r.maxY >= w.bounds.maxY - 1 && r.height > 120 ? max(0, w.bounds.maxY - r.minY) : 0
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) { keyboard = min(up, w.bounds.height * 0.7) }
        }
        .onChange(of: editing) { down = [] }
        .onDisappear { session.releaseKeys() }
    }

    private func drag(_ k: PlacedKey, in room: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { g in
                guard let i = keys.firstIndex(where: { $0.id == k.id }) else { return }
                if dragging?.id != k.id { withAnimation(.bouncy) { dragging = (k.id, CGPoint(x: keys[i].x, y: keys[i].y)) } }
                guard let from = dragging?.from else { return }
                keys[i].x = min(max(from.x + g.translation.width / room.width, 0), 1)
                keys[i].y = min(max(from.y + g.translation.height / room.height, 0), 1)
            }
            .onEnded { _ in withAnimation(.bouncy) { dragging = nil } }
    }
}

private struct Jiggle: ViewModifier {
    let on: Bool, seed: UInt16
    @Environment(\.accessibilityReduceMotion) private var still
    func body(content: Content) -> some View {
        if on, !still {
            TimelineView(.animation) { t in
                let a = t.date.timeIntervalSinceReferenceDate * 7 + Double(seed)
                content.rotationEffect(.degrees(sin(a) * 2.2)).offset(x: sin(a * 0.7) * 0.8, y: cos(a * 0.9) * 0.8)
            }
        } else { content }
    }
}

/// Raw touches: a button would wait to see whether a touch becomes a gesture,
/// and a plain view loses its touch when another finger starts one.
private struct KeyTouch: UIViewRepresentable {
    let name: String
    let press: (Bool) -> Void

    final class Pad: UIView {
        var press: (Bool) -> Void = { _ in }
        private let haptic = UIImpactFeedbackGenerator(style: .light)
        fileprivate var on = false { didSet { if on != oldValue { press(on); if on { haptic.impactOccurred() } } } }
        override func willMove(toWindow w: UIWindow?) { if w == nil { on = false } }
        override func accessibilityActivate() -> Bool { press(true); press(false); return true }
    }

    private final class Reader: UIGestureRecognizer, UIGestureRecognizerDelegate {
        init() { super.init(target: nil, action: nil); delegate = self; cancelsTouchesInView = false }
        private var pad: Pad? { view as? Pad }
        override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent) { pad?.on = true; if state == .possible { state = .began } }
        override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent) { if numberOfTouches <= t.count { pad?.on = false; state = .ended } }
        override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent) { pad?.on = false; state = .cancelled }
        override func reset() { super.reset(); pad?.on = false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }
    }

    func makeUIView(context: Context) -> Pad {
        let v = Pad()
        v.isAccessibilityElement = true
        v.accessibilityTraits = .keyboardKey
        v.addGestureRecognizer(Reader())
        return v
    }
    func updateUIView(_ v: Pad, context: Context) { v.press = press; v.accessibilityLabel = "\(name) key" }
}

/// Every key there is, to tap onto the screen.
struct KeyPalette: View {
    let system: Host.System
    @Binding var keys: [PlacedKey]
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Your keys").font(Theme.serif(25))
                    Text("Tap to add one, then drag it into place.").font(Theme.sans(14)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done", action: done).buttonStyle(SolidButton())
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Keys.all(system), id: \.title) { group in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(group.title).font(Theme.sans(13).weight(.semibold)).foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 7)], spacing: 7) {
                                ForEach(group.keys) { k in
                                    let there = keys.contains { $0.usage == k.usage }
                                    Button { toggle(k.usage) } label: {
                                        KeyFace(key: k).foregroundStyle(there ? .black : .primary)
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                            .background(there ? AnyShapeStyle(Theme.yellow) : AnyShapeStyle(.primary.opacity(0.09)), in: .rect(cornerRadius: 12))
                                    }
                                    .buttonStyle(PressableStyle())
                                    .accessibilityLabel(there ? "Remove \(k.name)" : "Add \(k.name)")
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)
        }
        .padding(18)
    }

    private func toggle(_ usage: UInt16) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.bouncy) {
            if keys.contains(where: { $0.usage == usage }) { return keys.removeAll { $0.usage == usage } }
            // The first free place along the bottom, clear of the controls.
            for y in [1, 0.86, 0.72, 0.58, 0.44] {
                for x in [0, 0.19, 0.38, 0.57, 0.76] where !(y == 1 && x > 0.7) && !keys.contains(where: { abs($0.x - x) < 0.15 && abs($0.y - y) < 0.1 }) {
                    return keys.append(PlacedKey(usage: usage, x: x, y: y))
                }
            }
            keys.append(PlacedKey(usage: usage, x: 0.5, y: 0.5))
        }
    }
}
