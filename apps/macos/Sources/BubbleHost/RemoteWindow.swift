import AppKit
import AVFoundation
import BubbleKit
import SwiftUI

/// Another computer in a window: its picture, and this Mac's mouse, keys,
/// sound, clipboard and files.
@MainActor @Observable
final class RemoteWindow: NSObject, NSWindowDelegate {
    enum Phase: Equatable { case connecting, live, reconnecting, failed(String) }
    let computer: Computer
    private(set) var phase = Phase.connecting
    private(set) var abilities: Set<Ability> = []
    private(set) var soundOn = true
    private(set) var microphoneOn = false
    private(set) var transfer: FileTransfers.Progress?

    private(set) var mode = ConnectionSettings.Mode.desktop
    /// A game has this Mac's mouse.
    private(set) var held = false
    private(set) var hint: String?
    @ObservationIgnored let computers: Computers
    var settings: ConnectionSettings { computers.settings(for: computer.key) }

    @ObservationIgnored private var used: ConnectionSettings
    @ObservationIgnored let window: NSWindow
    @ObservationIgnored let screen = RemoteScreen()
    @ObservationIgnored private let gone: () -> Void
    @ObservationIgnored private let line = CurrentSession()
    @ObservationIgnored private var audio: SessionAudio!
    @ObservationIgnored private var files: FileTransfers?
    @ObservationIgnored private var clipboard: ClipboardWatcher?
    @ObservationIgnored private var pads: PhoneGamepads?
    @ObservationIgnored private(set) var keyboard: KeyboardGrab?
    @ObservationIgnored private var session: ClientSession?
    @ObservationIgnored private var asked: StreamRequest?
    @ObservationIgnored private var resize: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var opened = false
    @ObservationIgnored private var keys: Set<UInt16> = []
    @ObservationIgnored private var buttons: Set<ControlMessage.Button> = []
    @ObservationIgnored private var totals = PointerTotals()
    @ObservationIgnored private var host: CursorUpdate?

    init(_ c: Computer, _ all: Computers, gone: @escaping () -> Void) {
        computer = c; computers = all; self.gone = gone
        used = all.settings(for: c.key)
        mode = used.mode; soundOn = used.sound; microphoneOn = used.microphone && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let room = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: min(1440, room.width * 0.85), height: min(900, room.height * 0.85)),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        let line = line
        audio = SessionAudio { line.session?.sendMicrophone($0) }
        window.title = c.name
        window.isReleasedWhenClosed = false
        window.contentMinSize = CGSize(width: 480, height: 320)
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = .black
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        screen.owner = self
        let cover = Passing(rootView: Cover(remote: self))
        cover.sizingOptions = []
        screen.frame = CGRect(origin: .zero, size: window.contentLayoutRect.size)
        cover.frame = screen.bounds
        cover.autoresizingMask = [.width, .height]
        screen.addSubview(cover)
        window.contentView = screen
        let bar = NSTitlebarAccessoryViewController()
        bar.layoutAttribute = .trailing
        bar.view = NSHostingView(rootView: Tools(remote: self))
        bar.view.frame.size = CGSize(width: 390, height: 28)
        window.addTitlebarAccessoryViewController(bar)
        window.center()
        keyboard = KeyboardGrab(window) { [weak self] in self?.key($0) }
        keyboard?.shortcuts = used.shortcuts
        keyboard?.switchMode = { [weak self] in if let self { self.set(self.mode == .game ? .desktop : .game) } }
    }

    func show() { window.makeKeyAndOrderFront(nil); window.makeFirstResponder(screen); NSApp.activate(); if session == nil, phase == .connecting { connect() } }

    // MARK: Connection

    private var request: StreamRequest {
        let k = window.backingScaleFactor, s = screen.bounds.size, o = settings
        // A size somebody chose is for more or less room, not for larger text.
        return StreamRequest(width: o.size?.width ?? Int(s.width * k), height: o.size?.height ?? Int(s.height * k), scale: o.scale ?? (o.size == nil ? k : 1),
                             frameRate: o.frameRate ?? min(120, window.screen?.maximumFramesPerSecond ?? 60),
                             bitrate: Int(o.megabits * 1_000_000), codec: o.h264 ? .h264 : .hevc).clamped
    }

    /// Dragging an edge passes through many sizes; only the last one matters.
    func resized() {
        guard session != nil else { return }
        resize?.cancel()
        resize = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, !window.inLiveResize, request != asked else { return }
            asked = request
            session?.send(.start(request: request))
        }
    }

    func settingsChanged() {
        let o = settings, was = used
        guard o != was, !closed else { return }
        used = o
        keyboard?.shortcuts = o.shortcuts
        if o.mode != was.mode { set(o.mode) }
        if o.sound != was.sound, o.sound != soundOn { toggleSound() }
        if o.microphone != was.microphone, o.microphone != microphoneOn { toggleMicrophone() }
        if o.clipboard != was.clipboard { shareClipboard() }
        resized()
    }
    private func shareClipboard() {
        if !used.clipboard { clipboard?.stop(); clipboard = nil } else if clipboard == nil, phase == .live { clipboard = ClipboardWatcher { [weak self] in self?.session?.send($0) } }
    }

    func retry() { withAnimation(.smooth) { phase = .connecting }; connect() }

    private func connect(attempt: Int = 0) {
        let c = computer
        Task {
            do {
                let s = try await ClientSession.connect(to: .init(addresses: c.addresses, port: c.port, hostKey: c.key), identity: Store.identity, name: Store.name)
                guard !closed else { return s.end() }
                generation += 1
                begin(s, generation)
            } catch {
                guard !closed else { return }
                if phase == .reconnecting, attempt < 6 { try? await Task.sleep(for: .seconds(1)); return connect(attempt: attempt + 1) }
                withAnimation(.smooth) { phase = .failed("Check that it's awake and that Bubble is open on it.") }
            }
        }
    }

    private func begin(_ s: ClientSession, _ g: Int) {
        session = s
        line.session = s
        host = nil
        totals = PointerTotals()
        keys = []; buttons = []
        let r = request
        asked = r
        files?.stopAll()
        let files = FileTransfers(folder: .downloadsDirectory, send: { [weak s] in s?.send($0) }, changed: { [weak self] p in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.moved(p) } }
        })
        self.files = files
        let sink = screen.sink, audio = audio!
        sink.reset(codec: r.codec)
        sink.onFailure = { [weak s] in s?.send(.requestKeyframe) }
        var h = ClientSession.Handlers()
        h.frame = { sink.receive($0) }
        h.cursor = { [weak self] c in DispatchQueue.main.async { MainActor.assumeIsolated { if let self, g == self.generation { self.host = c; if self.mode == .desktop { self.screen.showsPointer = c.visible } } } } }
        h.sound = { audio.receive($0) }
        h.message = { [weak self] m in
            if files.received(m) { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(m, g) } }
        }
        h.closed = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.lost(g) } } }
        s.start(r, handlers: h)
    }

    private func received(_ m: ControlMessage, _ g: Int) {
        guard g == generation, !closed else { return }
        switch m {
        case .started(let w, let h, let scale, let codec):
            screen.sink.expect(codec: codec)
            screen.desktop = CGSize(width: Double(w) / scale, height: Double(h) / scale)
            guard phase != .live else { return }
            withAnimation(.smooth) { phase = .live }
            session?.send(.sound(on: soundOn))
            if microphoneOn { session?.send(.microphone(on: true)) }
            audio.set(sound: soundOn, microphone: microphoneOn)
            if pads == nil { pads = PhoneGamepads(send: { [line] in line.session?.sendGamepad($0, index: $1) }, changed: { _ in }) }
            shareClipboard()
            if used.fullScreen, !opened, !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            opened = true
        case .cursorImage(let png, let w, let h, let x, let y): screen.setPointer(png, CGSize(width: w, height: h), CGPoint(x: x, y: y))
        case .problem(let text): withAnimation(.smooth) { phase = .failed(text) }
        case .abilities(let names):
            abilities = Set(names.compactMap(Ability.init(rawValue:)))
            if mode == .game { set(.game) }
        case .clipboard, .clipboardImage: clipboard?.set(m)
        default: break
        }
    }

    private func lost(_ g: Int) {
        guard g == generation, !closed else { return }
        session = nil
        line.session = nil
        release()
        files?.stopAll()
        if case .failed = phase { return }
        withAnimation(.smooth) { phase = .reconnecting }
        connect()
    }

    func windowWillClose(_ n: Notification) {
        guard !closed else { return }
        closed = true
        release()
        letGo()
        keyboard?.stop()
        pads?.stop()
        clipboard?.stop()
        audio.stop()
        files?.stopAll()
        session?.end()
        session = nil
        gone()
    }
    func windowDidResignKey(_ n: Notification) { release(); letGo() }
    func windowDidChangeBackingProperties(_ n: Notification) { resized() }
    func windowDidEndLiveResize(_ n: Notification) { resized() }

    // MARK: Tools

    func toggleSound() {
        soundOn.toggle()
        session?.send(.sound(on: soundOn))
        audio.set(sound: soundOn, microphone: microphoneOn)
    }
    func toggleMicrophone() {
        Task {
            if !microphoneOn, await !AVCaptureDevice.requestAccess(for: .audio) { return }
            microphoneOn.toggle()
            session?.send(.microphone(on: microphoneOn))
            audio.set(sound: soundOn, microphone: microphoneOn)
        }
    }
    func send(_ urls: [URL]) { for u in urls { files?.send(u) } }
    func chooseFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.prompt = "Send"
        p.beginSheetModal(for: window) { [weak self] r in MainActor.assumeIsolated { if r == .OK { self?.send(p.urls) } } }
    }
    private func moved(_ p: FileTransfers.Progress) {
        transfer = p
        guard p.state != .moving else { return }
        if p.state == .done, let f = p.file { DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: f.path) }
        Task { try? await Task.sleep(for: .seconds(4)); if transfer?.id == p.id { transfer = nil } }
    }

    // MARK: Input

    func set(_ m: ConnectionSettings.Mode) {
        guard m == .desktop || phase != .live || abilities.contains(.game) else {
            return say(computer.system == .linux ? "Update Bubble over there, then log out and in once" : "Update Bubble over there to use Game mode")
        }
        mode = m
        if abilities.contains(.game) { session?.send(.game(on: m == .game)) }
        if m == .game { grab() } else { release(); say("Remote desktop mode") }
        screen.showsPointer = true
    }

    /// Hides this Mac's pointer and keeps it still, over the picture, so that
    /// all movement goes to the game.
    func grab() {
        guard mode == .game, !held, phase == .live, abilities.contains(.game), window.isKeyWindow, NSApp.isActive else { return }
        held = true
        let middle = window.convertPoint(toScreen: screen.convert(CGPoint(x: screen.bounds.midX, y: screen.bounds.midY), to: nil))
        CGWarpMouseCursorPosition(CGPoint(x: middle.x, y: (NSScreen.screens.first?.frame.height ?? 0) - middle.y))
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        say("Game mode. ⌃⌘G gives your mouse back")
    }
    private func release() {
        guard held else { return }
        held = false
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        for b in buttons { session?.button(b, down: false) }
        buttons = []
    }
    private func say(_ s: String) {
        withAnimation(.smooth) { hint = s }
        Task { try? await Task.sleep(for: .seconds(3)); if hint == s { withAnimation(.smooth) { hint = nil } } }
    }

    /// Movement as the mouse made it, for games.
    func turn(_ dx: Double, _ dy: Double) {
        guard held, phase == .live, dx != 0 || dy != 0 else { return }
        session?.move(dx: dx * used.mouseSpeed, dy: dy * used.mouseSpeed)
    }

    /// The pointer here is the pointer there: each step makes up whatever
    /// distance is left between them, so they can't drift apart.
    func point(at p: CGPoint) {
        guard mode == .desktop, phase == .live, let session, let host, screen.desktop.width > 0 else { return }
        let (x, y) = host.predicted(totals), dx = p.x - x, dy = p.y - y
        guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return }
        totals.x += dx; totals.y += dy
        session.move(dx: dx, dy: dy)
    }
    func scroll(_ dx: Double, _ dy: Double) {
        let k = used.scrollSpeed * (used.reverseScrolling ? -1 : 1)
        if phase == .live { session?.move(dx: 0, dy: 0, scrollX: dx * k, scrollY: dy * k) }
    }
    func button(_ b: ControlMessage.Button, down: Bool, clicks: Int) {
        if mode == .game, !held, down { return grab() } // the click that begins isn't for the game
        guard phase == .live, buttons.contains(b) != down else { return }
        if down { buttons.insert(b) } else { buttons.remove(b) }
        session?.button(b, down: down, clicks: min(max(clicks, 1), 3))
    }

    private func key(_ e: KeyboardGrab.Key) {
        guard phase == .live, let session else { return }
        // Linux repeats held keys by itself; macOS needs to be told.
        if e.down, keys.contains(e.usage), computer.system == .linux { return }
        if e.down { keys.insert(e.usage) } else if keys.remove(e.usage) == nil { return }
        session.send(.key(usage: e.usage, down: e.down))
    }

    /// Nothing may stay down over there once this window isn't in use.
    private func letGo() {
        for k in keys { session?.send(.key(usage: k, down: false)) }
        for b in buttons { session?.button(b, down: false) }
        keys = []; buttons = []
    }

    /// For the self test.
    var status: String { "\(phase) \(Int(screen.desktop.width))x\(Int(screen.desktop.height)) frames \(screen.sink.count) pointer \(host.map { "\(Int($0.x)),\(Int($0.y))" } ?? "none") sound \(audio.counts.heard) \(mode)" }
}

/// The connection there is now, reachable from any thread.
final class CurrentSession: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _session: ClientSession?
    var session: ClientSession? { get { lock.withLock { _session } } set { lock.withLock { _session = newValue } } }
}

/// The keyboard, while the window is in front. In full screen that includes
/// what macOS keeps for itself, such as ⌘Tab, if Accessibility is allowed.
@MainActor
final class KeyboardGrab {
    struct Key { var usage: UInt16, down: Bool }
    var shortcuts = ConnectionSettings.Shortcuts.fullScreen
    var switchMode: () -> Void = {}
    private weak var window: NSWindow?
    private let pressed: (Key) -> Void
    private var monitor: Any?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    init(_ w: NSWindow, _ pressed: @escaping (Key) -> Void) {
        window = w; self.pressed = pressed
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            nonisolated(unsafe) let e = e
            return MainActor.assumeIsolated { self?.took(e) == true } ? nil : e
        }
        guard CGPreflightPostEventAccess() else { return }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, me in
            let grab = Unmanaged<KeyboardGrab>.fromOpaque(me!).takeUnretainedValue()
            nonisolated(unsafe) let event = event
            // On the main run loop, where it was added.
            let taken = MainActor.assumeIsolated { () -> Bool in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let t = grab.tap { CGEvent.tapEnable(tap: t, enable: true) }; return false }
                guard grab.shortcuts == .always || (grab.shortcuts == .fullScreen && grab.window?.styleMask.contains(.fullScreen) == true), let e = NSEvent(cgEvent: event) else { return false }
                return grab.took(e)
            }
            return taken ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let tap {
            source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
    }

    /// `anyway`: for the self test, which must not take the keyboard from whoever is using this Mac.
    @discardableResult func took(_ e: NSEvent, anyway: Bool = false) -> Bool {
        guard let window, anyway || (window.isKeyWindow && NSApp.isActive), window.attachedSheet == nil else { return false }
        // The two shortcuts kept here: ⌃⌘F for full screen, ⌃⌘G for games.
        if e.type != .flagsChanged, e.keyCode == 3 || e.keyCode == 5, e.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .control] {
            if e.type == .keyDown, !e.isARepeat { if e.keyCode == 3 { window.toggleFullScreen(nil) } else { switchMode() } }
            return true
        }
        guard let usage = KeyMap.usage[e.keyCode] else { return false }
        if e.type != .flagsChanged { pressed(Key(usage: usage, down: e.type == .keyDown)); return true }
        if usage == 0x39 { pressed(Key(usage: usage, down: true)); pressed(Key(usage: usage, down: false)); return true } // caps lock
        // Which side is down, as IOKit's device bits say.
        let bits: [UInt16: UInt] = [0xE0: 0x1, 0xE1: 0x2, 0xE5: 0x4, 0xE3: 0x8, 0xE7: 0x10, 0xE2: 0x20, 0xE6: 0x40, 0xE4: 0x2000]
        guard let bit = bits[usage] else { return false }
        pressed(Key(usage: usage, down: e.modifierFlags.rawValue & bit != 0))
        return true
    }
}

/// The picture, whose pointer is this Mac's own wearing the other one's shape.
@MainActor
final class RemoteScreen: NSView {
    private let video = AVSampleBufferDisplayLayer()
    let sink: FrameSink
    weak var owner: RemoteWindow?
    var desktop = CGSize.zero { didSet { if desktop != oldValue { needsLayout = true } } }
    var showsPointer = true { didSet { if showsPointer != oldValue { window?.invalidateCursorRects(for: self) } } }
    private var picture = CGRect.zero
    private var shape = NSCursor.arrow
    private static let nothing = NSCursor(image: NSImage(size: CGSize(width: 1, height: 1)), hotSpot: .zero)

    init() {
        sink = FrameSink(video.sampleBufferRenderer)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        video.videoGravity = .resize
        video.preventsDisplaySleepDuringVideoPlayback = true
        layer?.addSublayer(video)
        registerForDraggedTypes([.fileURL])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        picture = desktop.width > 0 ? AVMakeRect(aspectRatio: desktop, insideRect: bounds) : bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = picture
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); owner?.resized() }

    private var k: CGFloat { desktop.width > 0 ? picture.width / desktop.width : 1 }

    func setPointer(_ png: Data, _ size: CGSize, _ hot: CGPoint) {
        guard let i = NSImage(data: png), size.width > 0, size.height > 0, size.width < 300, size.height < 300 else { return }
        i.size = size
        shape = NSCursor(image: i, hotSpot: hot)
        window?.invalidateCursorRects(for: self)
    }
    override func resetCursorRects() { addCursorRect(picture, cursor: owner?.phase == .live && owner?.mode == .desktop ? (showsPointer ? shape : Self.nothing) : .arrow) }

    private func point(_ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        owner?.point(at: CGPoint(x: min(max((p.x - picture.minX) / k, 0), max(desktop.width - 1, 0)), y: min(max((p.y - picture.minY) / k, 0), max(desktop.height - 1, 0))))
    }
    private func moved(_ e: NSEvent) {
        guard owner?.held == true else { return point(e) }
        let raw = owner?.settings.rawMouse == true ? e.cgEvent : nil
        let x = raw?.getDoubleValueField(.eventUnacceleratedPointerMovementX) ?? 0, y = raw?.getDoubleValueField(.eventUnacceleratedPointerMovementY) ?? 0
        // Trackpads and some mice don't say.
        if x != 0 || y != 0 { owner?.turn(x, y) } else { owner?.turn(e.deltaX, e.deltaY) }
    }
    private func press(_ e: NSEvent, _ b: ControlMessage.Button, _ down: Bool) { point(e); owner?.button(b, down: down, clicks: e.clickCount) }

    override func mouseMoved(with e: NSEvent) { moved(e) }
    override func mouseDragged(with e: NSEvent) { moved(e) }
    override func rightMouseDragged(with e: NSEvent) { moved(e) }
    override func otherMouseDragged(with e: NSEvent) { moved(e) }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); press(e, .left, true) }
    override func mouseUp(with e: NSEvent) { press(e, .left, false) }
    override func rightMouseDown(with e: NSEvent) { press(e, .right, true) }
    override func rightMouseUp(with e: NSEvent) { press(e, .right, false) }
    override func otherMouseDown(with e: NSEvent) { if e.buttonNumber == 2 { press(e, .middle, true) } }
    override func otherMouseUp(with e: NSEvent) { if e.buttonNumber == 2 { press(e, .middle, false) } }
    override func scrollWheel(with e: NSEvent) {
        let step = e.hasPreciseScrollingDeltas ? 1 / k : 14
        owner?.scroll(e.scrollingDeltaX * step, e.scrollingDeltaY * step)
    }

    override func draggingEntered(_ i: any NSDraggingInfo) -> NSDragOperation { owner?.phase == .live ? .copy : [] }
    override func performDragOperation(_ i: any NSDraggingInfo) -> Bool {
        let urls = i.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        owner?.send(urls)
        return !urls.isEmpty
    }
}

/// Lets the mouse through to the picture once nothing covers it.
private final class Passing<V: View>: NSHostingView<V> {
    override func hitTest(_ p: NSPoint) -> NSView? { (superview as? RemoteScreen)?.owner?.phase == .live ? nil : super.hitTest(p) }
}

/// While there is no picture: the computer riding on its line, which then
/// draws the edge of the window.
private struct Cover: View {
    let remote: RemoteWindow
    @State private var move: OneLine.Move?
    @State private var gone = false

    var body: some View {
        GeometryReader { g in
            let middle = CGPoint(x: g.size.width / 2, y: g.size.height / 2), loops = OneLine.Pose.loops(center: middle, width: 260)
            ZStack {
                if !gone {
                    if remote.phase != .live {
                        Look.paper
                        Group {
                            ComputerFace(system: remote.computer.system, mood: failure == nil ? .looking : .asleep).frame(height: 92)
                                .position(x: middle.x, y: middle.y - 68)
                            VStack(spacing: 10) {
                                Text(remote.computer.name).font(Look.serif(28))
                                Text(failure ?? (remote.phase == .connecting ? "Waking it up" : "Lost it for a moment")).font(Look.sans(15)).foregroundStyle(Look.mute)
                                if failure != nil { Button("Try again") { remote.retry() }.buttonStyle(Solid()).padding(.top, 8) }
                            }
                            .frame(height: 160, alignment: .top).position(x: middle.x, y: middle.y + 108)
                        }
                        .foregroundStyle(Look.ink)
                        .transition(.opacity)
                    }
                    OneLine(move: move ?? .init(from: loops, to: loops, time: 0))
                }
            }
            .overlay(alignment: .bottom) {
                if let h = remote.hint, remote.phase == .live {
                    Text(h).font(Look.sans(14)).foregroundStyle(Look.ink).padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Look.paper.opacity(0.92), in: .capsule).padding(.bottom, 28).transition(.opacity)
                }
            }
            .onChange(of: g.size) { if remote.phase != .live { move = nil } }
            .onChange(of: remote.phase) { _, p in
                if p == .live {
                    move = .init(from: loops, to: .frame(CGRect(origin: .zero, size: g.size).insetBy(dx: 2.5, dy: 2.5), radius: 10), time: 0.7, trail: 0.5)
                    Task { try? await Task.sleep(for: .seconds(0.95)); if remote.phase == .live { withAnimation(.easeOut(duration: 0.35)) { gone = true } } }
                } else { gone = false; move = nil }
            }
        }
    }
    private var failure: String? { if case .failed(let t) = remote.phase { t } else { nil } }
}

private struct Tools: View {
    let remote: RemoteWindow
    @State private var adjusting = false
    var body: some View {
        HStack(spacing: 14) {
            Spacer(minLength: 0)
            if let t = remote.transfer {
                Text(t.state == .moving ? "\(t.name) \(Int(t.fraction * 100))%" : t.state == .done ? (t.incoming ? "\(t.name) is in Downloads" : "Sent \(t.name)") : "\(t.name) didn't make it")
                    .font(Look.sans(12)).foregroundStyle(Look.mute).lineLimit(1).truncationMode(.middle)
            }
            tool(remote.mode == .game ? "Game mode (⌃⌘G)" : "Remote desktop mode (⌃⌘G for games)", remote.mode == .game ? "gamecontroller.fill" : "cursorarrow", remote.mode == .game) { remote.set(remote.mode == .game ? .desktop : .game) }
            tool("Send files", "paperclip", false) { remote.chooseFiles() }
            if remote.abilities.contains(.sound) { tool("Sound", remote.soundOn ? "speaker.wave.2.fill" : "speaker.slash", remote.soundOn) { remote.toggleSound() } }
            if remote.abilities.contains(.microphone) { tool("Microphone", remote.microphoneOn ? "mic.fill" : "mic", remote.microphoneOn) { remote.toggleMicrophone() } }
            tool("Settings", "slider.horizontal.3", false) { adjusting = true }
                .popover(isPresented: $adjusting) { ComputerSettings(key: remote.computer.key, computers: remote.computers) }
        }
        .padding(.trailing, 12).frame(width: 390, height: 28)
        .disabled(remote.phase != .live)
    }
    private func tool(_ name: String, _ symbol: String, _ on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(name, systemImage: symbol, action: act).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(on ? Look.yellow : Look.ink).help(name)
    }
}
