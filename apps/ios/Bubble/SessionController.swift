import AVFoundation
import BubbleKit
import Observation
import SwiftUI
import UIKit

/// One connection to one computer, from tapping it until closing it.
@MainActor @Observable
final class SessionController: Identifiable {
    enum Phase: Equatable { case connecting, live, reconnecting, failed(String) }
    private(set) var phase = Phase.connecting
    let name: String
    let system: Host.System
    var heldModifiers: Set<UInt16> = []
    /// What this computer says it can do; empty until it has said so.
    private(set) var abilities: Set<Ability> = []
    private(set) var soundOn: Bool
    private(set) var microphoneOn = false
    private(set) var camera: PhoneCamera?
    private(set) var gamepads = 0
    /// Newest last. Finished ones go after a while.
    private(set) var transfers: [FileTransfers.Progress] = []
    /// A few words about something that just happened.
    var note: String?

    @ObservationIgnored let screen = RemoteScreen()
    @ObservationIgnored private var audio: SessionAudio!
    @ObservationIgnored private var pads: PhoneGamepads?
    @ObservationIgnored private var files: FileTransfers?
    /// Lets things made once talk to whichever connection there is now.
    @ObservationIgnored private let line = CurrentSession()
    /// Keys on the screen that a finger is on.
    @ObservationIgnored private var pressed: Set<UInt16> = []
    /// Super is held: a finger on the trackpad takes hold of windows.
    private(set) var grabbing = false
    @ObservationIgnored private var clipboardCount = UIPasteboard.general.changeCount
    @ObservationIgnored private var clipboardWatch: (any NSObjectProtocol)?
    @ObservationIgnored private let target: ClientSession.Target
    @ObservationIgnored private var settings: StreamSettings
    @ObservationIgnored private var session: ClientSession?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var resize: Task<Void, Never>?
    @ObservationIgnored private var pixels: (width: Int, height: Int)?
    @ObservationIgnored private var asked: StreamRequest?
    @ObservationIgnored private var totals = PointerTotals()
    @ObservationIgnored private var lastClick = (time: 0.0, count: 0, button: TrackpadEngine.Button.left)
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var framesBefore = 0
    /// Something from this connection has been shown.
    var hasPicture: Bool { screen.sink.count > framesBefore }
    @ObservationIgnored private var generation = 0

    var hostKey: Data { target.hostKey }

    init(host: Host, builtIn: Data?, settings: StreamSettings) {
        name = host.name; system = host.system; self.settings = settings; soundOn = settings.playSound
        target = .init(addresses: host.addresses, port: host.port ?? Host.defaultPort, hostKey: host.key ?? Data(), builtIn: builtIn)
        prepare()
    }

    private func prepare() {
        let line = line
        audio = SessionAudio { line.session?.sendMicrophone($0) }
    }

    // MARK: Connection

    /// The space there is for the picture, in points, and the screen's real density.
    func fit(_ size: CGSize, density: CGFloat) {
        guard size.width > 50, size.height > 50 else { return }
        pixels = (Int(size.width * density), Int(size.height * density))
        resize?.cancel()
        if session == nil { if work == nil { connect() } } else {
            // Folding passes through many sizes; only the last one matters.
            resize = Task { try? await Task.sleep(for: .milliseconds(180)); if !Task.isCancelled { askForSize() } }
        }
    }

    func apply(_ s: StreamSettings) {
        if s.playSound != settings.playSound { setSound(s.playSound) }
        settings = s
        if session != nil { askForSize() }
    }

    private var request: StreamRequest? {
        guard let pixels else { return nil }
        var w = pixels.width, h = pixels.height
        if case .fixed(let fw, let fh) = settings.resolution { (w, h) = (fw, fh) }
        return StreamRequest(width: w, height: h, scale: settings.scale, frameRate: settings.frameRate,
                             bitrate: Int(settings.megabits * 1_000_000), codec: settings.codec == .hevc ? .hevc : .h264).clamped
    }

    private func askForSize() {
        guard let r = request, r != asked else { return }
        asked = r
        session?.send(.start(request: r))
    }

    func retry() { phase = .connecting; work = nil; connect() }

    private func connect(attempt: Int = 0) {
        guard !closed, let r = request else { return }
        work = Task {
            do {
                let s = try await ClientSession.connect(to: target, identity: Identity.key, name: UIDevice.current.name)
                guard !closed else { return s.end() }
                generation += 1
                begin(s, request ?? r, generation)
            } catch {
                guard !closed, !Task.isCancelled else { return }
                if phase == .reconnecting, attempt < 6 {
                    try? await Task.sleep(for: .seconds(1))
                    return connect(attempt: attempt + 1)
                }
                phase = .failed("Check that it's awake and that Bubble is open on it.")
            }
        }
    }

    private func begin(_ s: ClientSession, _ r: StreamRequest, _ generation: Int) {
        session = s
        asked = r
        framesBefore = screen.sink.count
        totals = PointerTotals()
        line.session = s
        pressed = []
        grabbing = false
        files?.stopAll()
        transfers.removeAll { $0.state == .moving }
        let files = FileTransfers(folder: .documentsDirectory, send: { [weak s] in s?.send($0) }, changed: { [weak self] p in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.moved(p) } }
        })
        self.files = files
        let sink = screen.sink, audio = audio!
        sink.reset(codec: r.codec)
        var h = ClientSession.Handlers()
        h.frame = { sink.receive($0) }
        h.cursor = { [weak self] c in DispatchQueue.main.async { MainActor.assumeIsolated { self?.cursor(c, generation) } } }
        h.sound = { audio.receive($0) }
        h.message = { [weak self] m in
            if files.received(m) { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(m, generation) } }
        }
        h.closed = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.lost(generation) } } }
        sink.onFailure = { [weak s] in s?.send(.requestKeyframe) }
        s.start(r, handlers: h)
    }

    private func received(_ m: ControlMessage, _ g: Int) {
        guard g == generation else { return }
        switch m {
        case .started(let w, let h, let scale, let codec):
            screen.sink.expect(codec: codec)
            screen.desktop = CGSize(width: Double(w) / scale, height: Double(h) / scale)
            let first = phase != .live
            withAnimation(.smooth) { phase = .live }
            if first { resume() }
        case .cursorImage(let png, let w, let h, let x, let y):
            screen.setCursor(UIImage(data: png), size: CGSize(width: w, height: h), hotSpot: CGPoint(x: x, y: y))
        case .problem(let text): phase = .failed(text)
        case .abilities(let names): withAnimation(.smooth) { abilities = Set(names.compactMap(Ability.init(rawValue:))) }
        case .cameraKeyframe: camera?.requestKeyframe()
        case .clipboard(let text): UIPasteboard.general.string = text; copied()
        case .clipboardImage(let png): if let i = UIImage(data: png) { UIPasteboard.general.image = i; copied() }
        default: break
        }
    }

    private func cursor(_ c: CursorUpdate, _ g: Int) { if g == generation { screen.confirmed(c, totals) } }

    private func lost(_ g: Int) {
        guard g == generation, !closed else { return }
        session = nil
        line.session = nil
        files?.stopAll()
        if case .failed = phase { return }
        withAnimation(.smooth) { phase = .reconnecting }
        connect()
    }

    func close() {
        closed = true
        work?.cancel()
        releaseKeys()
        pads?.stop()
        pads = nil
        audio.stop()
        camera?.stop()
        camera = nil
        files?.stopAll()
        if let clipboardWatch { NotificationCenter.default.removeObserver(clipboardWatch) }
        session?.end()
        session = nil
        line.session = nil
    }

    // MARK: Everything besides the screen

    /// After connecting, and again after a dropped connection.
    private func resume() {
        session?.send(.sound(on: soundOn))
        audio.set(sound: soundOn, microphone: microphoneOn)
        if microphoneOn { session?.send(.microphone(on: true)) }
        if camera != nil { session?.send(.camera(on: true)); camera?.requestKeyframe() }
        if pads == nil {
            pads = PhoneGamepads(send: { [line] in line.session?.sendGamepad($0, index: $1) }, changed: { [weak self] n in
                guard let self, n != gamepads else { return }
                say(n > gamepads ? "Gamepad connected" : "Gamepad disconnected")
                gamepads = n
            })
        }
        if clipboardWatch == nil {
            clipboardWatch = NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.shareClipboard() }
            }
        }
        shareClipboard()
    }

    func setSound(_ on: Bool) {
        withAnimation(.bouncy) { soundOn = on }
        session?.send(.sound(on: on))
        audio.set(sound: on, microphone: microphoneOn)
    }

    func toggleMicrophone() {
        if microphoneOn { return setMicrophone(false) }
        Task {
            if await AVAudioApplication.requestRecordPermission() { setMicrophone(true) }
            else { say("Allow the microphone for Bubble in the Settings app") }
        }
    }
    private func setMicrophone(_ on: Bool) {
        withAnimation(.bouncy) { microphoneOn = on }
        session?.send(.microphone(on: on))
        audio.set(sound: soundOn, microphone: on)
    }

    func toggleCamera() {
        if let c = camera {
            c.stop()
            withAnimation(.bouncy) { camera = nil }
            session?.send(.camera(on: false))
            return
        }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else { return say("Allow the camera for Bubble in the Settings app") }
            session?.send(.camera(on: true))
            let c = PhoneCamera { [line] in line.session?.sendCamera($0, keyframe: $1, captureMs: $2) }
            withAnimation(.bouncy) { camera = c }
        }
    }

    func say(_ words: String) {
        withAnimation(.bouncy) { note = words }
        Task { try? await Task.sleep(for: .seconds(2.6)); if note == words { withAnimation(.bouncy) { note = nil } } }
    }

    // MARK: Files

    /// Copies first, since picked files can only be read for a moment.
    func sendFiles(_ urls: [URL]) {
        for u in urls {
            let allowed = u.startAccessingSecurityScopedResource()
            let copy = URL.temporaryDirectory.appending(path: UUID().uuidString)
            let ok = (try? FileManager.default.copyItem(at: u, to: copy)) != nil
            if allowed { u.stopAccessingSecurityScopedResource() }
            if ok { sendCopy(copy, name: u.lastPathComponent) } else { say("Couldn't read \(u.lastPathComponent)") }
        }
    }
    func sendCopy(_ f: URL, name: String) {
        guard let files else { return }
        files.send(f, name: name) { try? FileManager.default.removeItem(at: f) }
    }

    private func moved(_ p: FileTransfers.Progress) {
        withAnimation(.bouncy) {
            if let i = transfers.firstIndex(where: { $0.id == p.id }) { transfers[i] = p } else { transfers.append(p) }
        }
        guard p.state != .moving else { return }
        UINotificationFeedbackGenerator().notificationOccurred(p.state == .done ? .success : .error)
        Task {
            try? await Task.sleep(for: .seconds(p.incoming ? 8 : 3))
            withAnimation(.bouncy) { transfers.removeAll { $0.id == p.id } }
        }
    }
    func dismiss(_ p: FileTransfers.Progress) {
        if p.state == .moving { files?.cancel(p.id) }
        withAnimation(.bouncy) { transfers.removeAll { $0.id == p.id } }
    }

    // MARK: Clipboard

    private func copied() { clipboardCount = UIPasteboard.general.changeCount }

    /// Sends what was copied on the phone since last time. iOS asks the first
    /// time, and remembers the answer given in the Settings app.
    func shareClipboard() {
        guard settings.shareClipboard, session != nil, phase == .live, UIPasteboard.general.changeCount != clipboardCount else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-noclipboard") { return }
        #endif
        sendClipboard()
    }

    private func sendClipboard() {
        copied()
        let p = UIPasteboard.general
        if p.hasStrings, let t = p.string { session?.send(.clipboard(text: t)) }
        else if p.hasImages, let d = p.image?.pngData(), d.count < 16 << 20 { session?.send(.clipboardImage(png: d)) }
    }

    // MARK: Input

    func handle(_ e: TrackpadEngine.Event) {
        guard let session, phase == .live else { return }
        // A finger's width of travel covers the same share of the picture at any scale.
        let k = screen.pointsPerDesktopPoint > 0 ? 1 / screen.pointsPerDesktopPoint : 1
        switch e {
        case .move(let d):
            totals.x += d.dx * k; totals.y += d.dy * k
            session.move(dx: d.dx * k, dy: d.dy * k)
            screen.moved(totals)
        case .scroll(let d): session.move(dx: 0, dy: 0, scrollX: d.dx * k, scrollY: d.dy * k)
        case .scrollEnded: break
        case .click(let b):
            let now = CACurrentMediaTime()
            let n = b == lastClick.button && now - lastClick.time < 0.4 ? lastClick.count % 3 + 1 : 1
            lastClick = (now, n, b)
            session.button(b.wire, down: true, clicks: n)
            session.button(b.wire, down: false, clicks: n)
        case .button(let b, let down): session.button(b.wire, down: down)
        }
    }

    func key(_ usage: UInt16, down: Bool) { session?.send(.key(usage: usage, down: down)) }

    /// A key on the screen, for as long as a finger is on it.
    func press(_ usage: UInt16, down: Bool) {
        guard pressed.contains(usage) != down else { return }
        if down { pressed.insert(usage) } else { pressed.remove(usage) }
        let grab = system == .linux && !pressed.isDisjoint(with: [0xE3, 0xE7])
        if grab != grabbing { grabbing = grab }
        if let b = Keys.mouse(usage) { session?.button(b, down: down) } else { key(usage, down: down) }
    }
    /// Nothing may stay down once nobody is touching the phone.
    func releaseKeys() { for k in pressed { press(k, down: false) } }

    /// A key pressed on screen, together with any held modifiers.
    func tap(_ usage: UInt16) {
        let held = heldModifiers.sorted()
        for m in held { key(m, down: true) }
        key(usage, down: true); key(usage, down: false)
        for m in held.reversed() { key(m, down: false) }
        heldModifiers = []
    }

    func type(_ text: String) {
        if text == "\n" { return tap(0x28) }
        if text == "\t" { return tap(0x2B) }
        // With a modifier down it is a shortcut, not text.
        if !heldModifiers.isEmpty || !pressed.isEmpty, text.count == 1, let u = Keys.usage(text.lowercased().first!) { return tap(u) }
        session?.send(.text(text: text))
    }

    func paste() {
        sendClipboard()
        // A moment for the computer to take it in.
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            let command: UInt16 = system == .mac ? 0xE3 : 0xE0
            key(command, down: true); key(0x19, down: true); key(0x19, down: false); key(command, down: false)
        }
    }

    var status: String {
        let p = screen.pointer
        return "\(phase == .live ? "live" : "\(phase)") \(Int(screen.desktop.width))x\(Int(screen.desktop.height)), frames \(screen.sink.count), pointer \(Int(p.x)) \(Int(p.y)), sound \(audio.counts.heard), microphone \(audio.counts.sent)"
    }
}

/// The connection there is now, reachable from any thread.
final class CurrentSession: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _session: ClientSession?
    var session: ClientSession? { get { lock.withLock { _session } } set { lock.withLock { _session = newValue } } }
}

private extension TrackpadEngine.Button {
    var wire: ControlMessage.Button { switch self { case .left: .left; case .right: .right; case .middle: .middle } }
}

