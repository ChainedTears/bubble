import BubbleKit
import SwiftUI

/// Where a computer's parts are on the first page.
struct Tile: Equatable { var face = CGRect.zero, line = CGRect.zero, name = CGRect.zero }

/// One computer, filling the screen. Its line leaves the first page with it,
/// scribbles while it waits, draws the screen, and at the end lies down again.
struct SessionView: View {
    let session: SessionController
    /// Where it is on the first page now, or nil if it isn't there yet.
    let home: () -> Tile?
    let closed: () -> Void

    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var line = OneLine.Move(from: .flat(.zero), to: .flat(.zero))
    /// The line is around the desktop rather than on its own.
    @State private var framed = false
    @State private var grow = 0.0
    @State private var fold = 0.0
    @State private var gather = 0.0
    @State private var picture = 0.0
    @State private var page = 0.0
    @State private var face = true
    @State private var away = true
    @State private var ready = false
    @State private var showing = false
    @State private var leaving = false
    @State private var act: Task<Void, any Error>?
    @State private var keyboard = false
    @State private var editingKeys = false
    @State private var keys: [PlacedKey] = []
    @State private var tick = 0

    var body: some View {
        GeometryReader { geo in
            let p = Places(geo.size)
            ZStack {
                Theme.paper.opacity(page)
                desktop.opacity(picture)
                    .modifier(Framed(grow: grow, fold: fold, gather: gather, lined: framed, small: p.small, floor: p.floor, size: geo.size))
                if !framed { OneLine(move: line) }
                waiting(p)
            }
            .onChange(of: session.phase) { _, now in phaseChanged(now, p) }
            .onAppear { if act == nil { arrive(p) } }
        }
        .ignoresSafeArea()
        .onAppear { keys = store.host(named: session.hostKey)?.placedKeys ?? PlacedKey.defaults(session.system) }
        .onChange(of: keys) { _, k in if editingKeys { store.setKeys(k, for: session.hostKey) } }
        .onChange(of: keyboard) { _, on in session.screen.makesRoomForKeyboard = on }
        .onChange(of: store.settings(for: session.hostKey)) { _, s in session.apply(s) }
        .onChange(of: scene) { _, s in if s == .active { session.shareClipboard() } else { session.releaseKeys() } }
        #if DEBUG
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
            tick += 1
            if session.screen.sink.stalls > 0 { NSLog("decoder stalled %d times", session.screen.sink.stalls) }
        } // for the UI tests
        #endif
    }

    private var desktop: some View {
        SessionLayout { size in
            RemoteScreenView(screen: session.screen)
                .onChange(of: size, initial: true) { session.fit(size, density: density) }
        } pad: { separate in
            ZStack {
                if separate {
                    RoundedRectangle(cornerRadius: 28).fill(Theme.card).strokeBorder(Theme.line, lineWidth: 1.5).padding(12)
                }
                TrackpadView(settings: store.settings(for: session.hostKey).trackpad, status: status, grabbing: session.grabbing) { session.handle($0) }
            }
        }
        .background { KeyboardView(session: session, shown: $keyboard).frame(width: 1, height: 1) }
        .overlay {
            if editingKeys {
                Color.black.opacity(0.35).transition(.opacity)
                GeometryReader { geo in VStack {
                    KeyPalette(system: session.system, keys: $keys) { withAnimation(.spring(duration: 0.45, bounce: 0.2)) { editingKeys = false } }
                        .frame(maxWidth: 460, maxHeight: 380).glassEffect(.regular, in: .rect(cornerRadius: 34)).padding(.horizontal, 14).padding(.top, geo.size.height < 520 ? 16 : 54)
                    Spacer(minLength: 100) // the usual row of keys stays in reach
                }.frame(maxWidth: .infinity) }
                .transition(.scale(scale: 0.1, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .overlay { if showing || editingKeys { KeyLayer(session: session, keys: $keys, editing: editingKeys).transition(.opacity) } }
        .overlay { if showing, !editingKeys { SessionControls(session: session, keyboard: $keyboard, editingKeys: $editingKeys) { leave() }.transition(.scale(scale: 0.4, anchor: .bottomTrailing).combined(with: .opacity)) } }
        .background(.black)
    }

    // MARK: Coming and going

    /// Where things wait in the middle of the screen.
    private struct Places {
        let size: CGSize, floor: CGFloat, small: CGRect
        init(_ s: CGSize) {
            size = s
            floor = s.height * 0.4 + 40
            // The same shape as the phone, standing where the line is.
            let k = min(230 / max(s.width, 1), min(230, s.height * 0.4) / max(s.height, 1)), w = s.width * k, h = s.height * k
            small = CGRect(x: (s.width - w) / 2, y: floor + 14 - h, width: w, height: h)
        }
        var center: CGPoint { CGPoint(x: size.width / 2, y: floor) }
        var loops: OneLine.Pose { .loops(center: center, width: min(210, size.width * 0.6)) }
        func flat(_ w: CGFloat) -> OneLine.Pose { .flat(CGRect(x: center.x - w / 2, y: floor - 2.5, width: w, height: 5)) }
    }

    /// One thing at a time; whatever was happening stops.
    private func perform(_ steps: @escaping () async throws -> Void) {
        act?.cancel()
        act = Task { try await steps() }
    }
    private func pause(_ s: Double) async throws { try await Task.sleep(for: .seconds(still ? min(s, 0.2) : s)) }

    private func arrive(_ p: Places) {
        let from: OneLine.Pose = home().map { .flat($0.line) } ?? p.flat(6)
        line = .init(from: from, to: p.loops, time: 0.62, trail: 0.35)
        withAnimation(.easeOut(duration: 0.4)) { page = 1 }
        withAnimation(.spring(duration: 0.6, bounce: 0.22)) { away = false }
        perform {
            try await pause(0.62)
            ready = true
            if session.phase == .live { try await open(p) }
        }
    }

    private func phaseChanged(_ now: SessionController.Phase, _ p: Places) {
        guard ready, !leaving else { return }
        switch now {
        case .live: if !showing { perform { try await open(p) } }
        case .failed:
            perform {
                if framed { try await shrink(p) }
                withAnimation(.smooth) { face = true }
                line = .init(from: line.to, to: p.flat(150), time: 0.5)
            }
        case .connecting, .reconnecting:
            perform {
                let from = framed ? p.flat(p.small.width) : line.to
                if framed { try await shrink(p) }
                withAnimation(.bouncy) { face = true }
                if from != p.loops { line = .init(from: from, to: p.loops, time: 0.5) }
                try await pause(0.5)
                if session.phase == .live { try await open(p) }
            }
        }
    }

    /// The scribble closes into a small screen, which grows until it is this one.
    private func open(_ p: Places) async throws {
        // Not before there is something to see, though not for ever.
        for _ in 0..<200 where !session.hasPicture { try await Task.sleep(for: .milliseconds(25)) }
        grow = 0; fold = 0; gather = 0
        line = .init(from: line.to, to: .frame(p.small, radius: Framed.radius), time: 0.5, trail: 0.5)
        withAnimation(.easeIn(duration: 0.22).delay(0.1)) { face = false }
        withAnimation(.easeOut(duration: 0.3).delay(still ? 0 : 0.3)) { picture = 1 }
        try await pause(0.52)
        framed = true
        withAnimation(still ? nil : .spring(duration: 0.55, bounce: 0)) { grow = 1 }
        try await pause(0.36)
        withAnimation(still ? nil : .easeInOut(duration: 0.5)) { gather = 1 }
        try await pause(0.4)
        withAnimation(.spring(duration: 0.45, bounce: 0.4)) { showing = true }
    }

    /// Back into a small screen, which folds flat and is a line again.
    private func shrink(_ p: Places) async throws {
        keyboard = false; editingKeys = false
        withAnimation(.easeIn(duration: 0.14)) { showing = false }
        withAnimation(still ? nil : .easeOut(duration: 0.3)) { gather = 0 }
        try await pause(0.2)
        withAnimation(still ? nil : .spring(duration: 0.5, bounce: 0)) { grow = 0 }
        try await pause(0.42)
        withAnimation(still ? nil : .easeIn(duration: 0.2)) { fold = 1 }
        try await pause(0.2)
        line = .init(from: p.flat(p.small.width), to: p.flat(p.small.width), time: 0.01)
        framed = false; picture = 0
    }

    private func leave() {
        guard !leaving else { return }
        leaving = true
        let p = Places(screenSize)
        perform {
            var from = line.to
            if framed { try await shrink(p); from = p.flat(p.small.width) }
            session.close()
            let tile = home()
            line = .init(from: from, to: tile.map { .flat($0.line) } ?? p.flat(6), time: 0.5, trail: 0.2)
            withAnimation(.spring(duration: 0.3, bounce: 0.4)) { face = true }
            withAnimation(.spring(duration: 0.52, bounce: 0.18)) { away = true }
            withAnimation(.easeIn(duration: 0.35).delay(0.12)) { page = 0 }
            try await pause(0.54)
            closed()
        }
    }

    private var screenSize: CGSize {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.bounds.size }.first ?? CGSize(width: 400, height: 800)
    }

    // MARK: Waiting

    private var failure: String? { if case .failed(let why) = session.phase { why } else { nil } }

    /// The computer riding on its line, with its name underneath, as on the first page.
    @ViewBuilder private func waiting(_ p: Places) -> some View {
        let tile = away ? home() : nil, height = tile?.face.height ?? 92
        ComputerFace(system: session.system, mood: leaving ? .awake : failure == nil ? .looking : .asleep)
            .frame(height: height)
            .modifier(Riding(on: failure == nil && !away && !leaving))
            // Up from the line, and back down into it.
            .scaleEffect(x: face ? 1 : 0.7, y: face ? 1 : 0.05, anchor: .bottom)
            .opacity(face && (tile != nil || !away) ? 1 : 0)
            .position(tile.map { CGPoint(x: $0.face.midX, y: $0.face.midY) } ?? CGPoint(x: p.center.x, y: p.floor - height / 2 - (failure == nil && !leaving ? 24 : 3)))
            .allowsHitTesting(false)
        // The name is the one from the first page, on its way.
        Text(session.name).font(Theme.serif(25)).lineLimit(1).fixedSize()
            .scaleEffect(away ? 1 : 1.16)
            .opacity(face && (tile != nil || !away) ? 1 : 0)
            .position(tile.map { CGPoint(x: $0.name.midX, y: $0.name.midY) } ?? CGPoint(x: p.center.x, y: p.floor + 44))
            .allowsHitTesting(false)
        if face, !away, !leaving, !framed {
            VStack(spacing: 14) {
                if let failure {
                    Text(failure).foregroundStyle(Theme.mute).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("Try again") { withAnimation(.smooth) { session.retry() } }.buttonStyle(SolidButton())
                        Button("Close") { leave() }.padding(12)
                    }
                } else {
                    Text(session.phase == .reconnecting ? "Lost it for a moment" : "Waking it up").foregroundStyle(Theme.mute)
                    Button("Cancel") { leave() }.foregroundStyle(Theme.mute).padding(12)
                }
            }
            .padding(.horizontal, 30).frame(width: p.size.width).frame(maxHeight: .infinity, alignment: .top).padding(.top, p.floor + 70)
            .transition(.opacity)
        }
    }

    private var status: String { _ = tick; return session.status }

    private var density: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.nativeScale }.first ?? 3
    }
}

/// Bobbing along on the running line.
private struct Riding: ViewModifier {
    let on: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    func body(content: Content) -> some View {
        TimelineView(.animation(paused: !on || still)) { t in
            let a = on && !still ? t.date.timeIntervalSinceReferenceDate * 5.2 : 0
            content.rotationEffect(.degrees(sin(a) * 2.6), anchor: .bottom).offset(y: on ? abs(sin(a / 2)) * -5 : 0)
        }
    }
}
