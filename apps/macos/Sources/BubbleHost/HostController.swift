import AppKit
import BubbleKit
import CryptoKit
import Observation

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

struct Phone: Codable, Identifiable, Equatable { var id: Data; var name: String }

@MainActor @Observable
final class HostController {
    enum Listening: Equatable { case starting, on(UInt16), failed }
    private(set) var listening = Listening.starting
    private(set) var connected: String?
    private(set) var problem: String?
    /// The newest transfer, for the window and the menu.
    private(set) var transfer: FileTransfers.Progress?
    private(set) var phones: [Phone]
    private(set) var invite: PairingInvite?
    private(set) var canCapture = CGPreflightScreenCaptureAccess()
    private(set) var canControl = CGPreflightPostEventAccess()
    var ready: Bool { demo || (canCapture && canControl) }

    let demo: Bool
    @ObservationIgnored private var server: HostServer!
    @ObservationIgnored private var bridge: Bridge!
    @ObservationIgnored private var session: HostSession?
    @ObservationIgnored private var phoneDisplay: PhoneDisplay?
    @ObservationIgnored private var source: (any PictureSource)?
    @ObservationIgnored private var input: Input?
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var cursorTimer: Timer?
    @ObservationIgnored private var lastCursor = CGPoint(x: -1, y: -1)
    @ObservationIgnored private var cursorHash = 0
    @ObservationIgnored private var cursorTick = 0
    @ObservationIgnored private var demoPointer = CGPoint.zero
    @ObservationIgnored private var files: FileTransfers?
    @ObservationIgnored private var clipboard: ClipboardWatcher?
    @ObservationIgnored private weak var clipboardFor: HostSession?
    @ObservationIgnored private var wantsSound = false
    @ObservationIgnored private var game = false
    var sharing = Store.sharing { didSet { if !demo { Store.sharing = sharing }; applySound(); applyClipboard() } }
    @ObservationIgnored private var awake: (any NSObjectProtocol)?

    init(demo: Bool) {
        self.demo = demo
        phones = demo ? [] : Store.phones
        bridge = Bridge(self, paired: Set(phones.map(\.id)))
        let name = Host.current().localizedName ?? "Mac"
        server = HostServer(name: demo ? "Demo Mac" : name, identity: demo ? .init() : Store.identity, delegate: bridge,
                            builtIn: demo ? Store.demoAppSecret : Store.appSecret)
    }

    func start(port: UInt16 = 47600) {
        server.start(port: port, advertise: !demo) { [weak self] p in
            Task { @MainActor in self?.listening = p.map { .on($0) } ?? .failed; self?.log("listening \(p.map(String.init) ?? "failed")") }
        }
    }

    func refreshPermissions() {
        canCapture = CGPreflightScreenCaptureAccess()
        canControl = CGPreflightPostEventAccess()
    }

    func makeInvite() -> PairingInvite? {
        guard case .on(let port) = listening else { return nil }
        invite = server.makeInvite(addresses: demo ? ["127.0.0.1"] : Addresses.all, port: port, system: "mac")
        return invite
    }
    func cancelInvite() { invite = nil; server.cancelInvite() }

    func forget(_ p: Phone) {
        phones.removeAll { $0 == p }
        Store.phones = phones
        bridge.setPaired(Set(phones.map(\.id)))
        disconnect()
    }
    func disconnect() { session?.end() }

    /// Puts the displays back before quitting.
    func shutDown() { input?.releaseAll(); server.stop() }

    // MARK: From the bridge

    fileprivate func paired(_ key: Data, _ name: String) {
        phones.removeAll { $0.id == key }
        phones.append(Phone(id: key, name: name))
        if !demo { Store.phones = phones }
        invite = nil
        log("paired \(name)")
    }

    fileprivate func began(_ s: HostSession) {
        session = s
        connected = s.clientName
        problem = nil
        log("session began \(s.clientName)")
        wantsSound = false
        game = false
        transfer = nil
        let folder = demo ? URL.temporaryDirectory.appending(path: "bubble-demo-files") : sharing.place
        files?.stopAll()
        files = FileTransfers(folder: folder, send: { [weak s] in s?.send($0) }, changed: { [weak self] p in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.moved(p) } }
        })
        applyClipboard()
    }

    private func applyClipboard() {
        guard !demo, sharing.clipboard, let s = session else { clipboard?.stop(); clipboard = nil; return }
        if clipboard == nil || clipboardFor !== s { clipboard?.stop(); clipboard = ClipboardWatcher { [weak s] in s?.send($0) }; clipboardFor = s }
    }

    private func moved(_ p: FileTransfers.Progress) {
        transfer = p
        if p.state != .moving { log("file \(p.name) \(p.state)") }
        guard p.state == .done, let f = p.file, !demo else { return }
        // Bounces the Downloads folder in the Dock, as a browser does.
        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: f.path)
    }

    func send(_ urls: [URL]) { for u in urls { files?.send(u) } }
    func chooseFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.prompt = "Send"
        NSApp.activate()
        p.begin { [weak self] r in MainActor.assumeIsolated { if r == .OK { self?.send(p.urls) } } }
    }

    private func applySound() {
        guard let s = session else { return }
        guard wantsSound, sharing.sound, let e = OpusEncoder(channels: 2, bitrate: 128_000) else { source?.onSound = nil; return }
        nonisolated(unsafe) let encoder = e // used only on the queue that calls it
        source?.onSound = { [weak s] in for f in encoder.encode($0) { s?.sendSound(f) } }
    }

    fileprivate func ended(_ s: HostSession) {
        guard session === s else { return }
        files?.stopAll()
        files = nil
        clipboard?.stop()
        clipboard = nil
        log("session ended")
        session = nil
        connected = nil
        bridge.microphone = nil
        bridge.camera = nil
        cursorTimer?.invalidate()
        input?.releaseAll()
        input = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        let before = starting, old = source
        source = nil
        starting = Task {
            await before?.value
            await old?.stop()
            // If a phone reconnected meanwhile, it is using this display.
            if session == nil { phoneDisplay = nil }
        }
    }

    fileprivate func received(_ m: ControlMessage, _ s: HostSession) {
        guard session === s, files?.received(m) != true else { return }
        switch m {
        case .start(let r): restart(r.clamped, s)
        case .requestKeyframe: log("keyframe wanted"); source?.requestKeyframe()
        case .button(let b, let down, let clicks, _): input?.button(b, down: down, clicks: clicks); log("button \(b) \(down) x\(clicks)")
        case .key(let usage, let down): input?.key(usage, down: down); log("key \(String(usage, radix: 16)) \(down)")
        case .text(let t): input?.text(t); log("text of \(t.count)")
        case .clipboard, .clipboardImage: clipboard?.set(m); log("clipboard")
        case .sound(let on): wantsSound = on; applySound(); log("sound \(on)")
        case .game(let on): game = on; source?.showPointer(on); log("game \(on)")
        case .microphone(let on): bridge.microphone = on && !demo ? PhoneMicrophone() : nil; log("microphone \(on)")
        case .camera(let on): bridge.camera = on && !demo ? VirtualCamera { [weak s] in s?.send(.cameraKeyframe) } : nil; log("camera \(on)")
        default: break
        }
    }

    fileprivate func moved(_ dx: Double, _ dy: Double, _ sx: Double, _ sy: Double) {
        if let input {
            input.move(dx: dx, dy: dy)
            if sx != 0 || sy != 0 { input.scroll(sx, sy) }
        } else if let size = source?.geometry.size {
            demoPointer.x = min(max(demoPointer.x + dx, 0), size.width - 1)
            demoPointer.y = min(max(demoPointer.y + dy, 0), size.height - 1)
        }
        reportCursor(force: true)
    }

    // MARK: Streaming

    /// Also used to resize: the old picture runs until the new one is ready.
    private func restart(_ r: StreamRequest, _ s: HostSession) {
        guard demo || (canCapture && canControl) else {
            refreshPermissions()
            guard canCapture && canControl else {
                s.send(.problem(message: "Bubble on this Mac still needs permission. Open it there to finish setting up."))
                return
            }
            return restart(r, s)
        }
        let before = starting
        starting = Task {
            await before?.value
            guard session === s else { return }
            await source?.stop()
            source = nil
            do {
                let demo = demo, count = Counter()
                let output: VideoEncoder.Output = { data, key, ms in
                    // The demo loses a frame now and then, as Wi-Fi does.
                    if demo, count.next() % 100 == 50 { return s.skipFrame() }
                    s.sendVideo(data, keyframe: key, captureMs: ms)
                }
                let new: any PictureSource
                if demo { new = try DemoSource(r, output: output) } else {
                    let d = try phoneDisplay ?? PhoneDisplay()
                    phoneDisplay = d
                    new = try await ScreenSource.start(on: d, r, output: output) { _ in }
                }
                guard session === s else { return await new.stop() }
                source = new
                s.send(.started(width: r.width, height: r.height, scale: Double(r.width) / new.geometry.size.width, codec: r.codec))
                let can: [Ability] = [.sound, .files, .game] + (demo ? [.microphone, .camera, .gamepad] : (PhoneMicrophone.cable != nil ? [.microphone] : []) + (VirtualCamera.installed != nil ? [.camera] : []))
                s.send(.abilities(names: can.map(\.rawValue)))
                applySound()
                new.showPointer(game)
                new.requestKeyframe()
                log("streaming \(r.width)x\(r.height) at \(r.frameRate), \(r.codec.rawValue)")
                if let id = new.display {
                    if input == nil { input = Input(display: id) }
                    input?.display = id
                    input?.center()
                } else { demoPointer = CGPoint(x: new.geometry.size.width / 2, y: new.geometry.size.height / 2) }
                if awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical], reason: "Streaming to a phone") }
                cursorHash = 0
                watchCursor()
            } catch {
                problem = error.localizedDescription
                log("failed: \(error)")
                s.send(.problem(message: error.localizedDescription))
            }
        }
    }

    private func watchCursor() {
        cursorTimer?.invalidate()
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.reportCursor(force: false) } }
        RunLoop.main.add(t, forMode: .common)
        cursorTimer = t
        reportCursor(force: true)
    }

    private func reportCursor(force: Bool) {
        guard let session, source != nil else { return }
        let p = input?.pointer ?? demoPointer
        cursorTick += 1
        // Repeated now and then in case the last update was lost.
        if force || p != lastCursor || cursorTick % 15 == 0 {
            lastCursor = p
            session.sendCursor(x: p.x, y: p.y, visible: true)
        }
        guard input != nil, cursorTick % 3 == 0, let c = NSCursor.currentSystem else { return }
        guard let rep = c.image.representations.max(by: { $0.pixelsWide < $1.pixelsWide }),
              let image = rep.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        var h = Hasher()
        h.combine(png); h.combine(c.hotSpot.x); h.combine(c.hotSpot.y)
        let hash = h.finalize()
        guard hash != cursorHash else { return }
        cursorHash = hash
        session.send(.cursorImage(png: png, width: c.image.size.width, height: c.image.size.height, hotX: c.hotSpot.x, hotY: c.hotSpot.y))
    }

    fileprivate func log(_ s: String) {
        guard demo else { return }
        print("HOST", String(format: "%.2f", ProcessInfo.processInfo.systemUptime), s)
        fflush(stdout)
    }
}

/// Carries the server's calls to the main actor, in order.
private final class Bridge: HostServerDelegate, @unchecked Sendable {
    private weak var owner: HostController?
    private let lock = NSLock()
    private var paired: Set<Data>
    private var _microphone: PhoneMicrophone?
    var microphone: PhoneMicrophone? {
        get { lock.withLock { _microphone } }
        set { let old = lock.withLock { let o = _microphone; _microphone = newValue; return o }; old?.stop() }
    }
    private var _camera: VirtualCamera?
    var camera: VirtualCamera? {
        get { lock.withLock { _camera } }
        set { let old = lock.withLock { let o = _camera; _camera = newValue; return o }; old?.stop() }
    }
    private let heard = Counter()

    init(_ owner: HostController, paired: Set<Data>) { self.owner = owner; self.paired = paired }
    func setPaired(_ p: Set<Data>) { lock.withLock { paired = p } }

    private func main(_ f: @escaping @MainActor (HostController) -> Void) {
        DispatchQueue.main.async { [weak owner] in MainActor.assumeIsolated { if let owner { f(owner) } } }
    }
    func isPaired(_ key: Data) -> Bool { lock.withLock { paired.contains(key) } }
    func didPair(_ key: Data, name: String) {
        lock.withLock { _ = paired.insert(key) }
        main { $0.paired(key, name) }
    }
    func session(_ s: HostSession, heard opus: Data?) {
        microphone?.receive(opus)
        if heard.next() == 50 { main { $0.log("heard the microphone") } }
    }
    func session(_ s: HostSession, saw packet: Data) { camera?.receive(packet) }
    func sessionBegan(_ s: HostSession) { main { $0.began(s) } }
    func sessionEnded(_ s: HostSession) { main { $0.ended(s) } }
    func session(_ s: HostSession, received m: ControlMessage) { main { $0.received(m, s) } }
    func session(_ s: HostSession, movedBy dx: Double, _ dy: Double, scrolledBy sx: Double, _ sy: Double) { main { $0.moved(dx, dy, sx, sy) } }
}

enum Store {
    static let appSecret = OneTimeSecret(file: folder.appending(path: "app-secret"))
    static let demoAppSecret = OneTimeSecret(file: .temporaryDirectory.appending(path: "bubble-demo-app-secret"))

    /// The link that make-ipa.sh builds into the phone app.
    static func appLink() -> URL? {
        appSecret.create().map {
            PairingInvite(name: Host.current().localizedName ?? "Mac", system: "mac", addresses: Addresses.all, port: 47600,
                          hostKey: identity.publicKey.rawRepresentation, secret: $0).url
        }
    }

    private static let folder: URL = {
        let u = URL.applicationSupportDirectory.appending(path: "Bubble")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }()

    /// This Mac's long-term key, readable only by this user.
    static let identity: HostServer.Identity = {
        let file = folder.appending(path: "identity")
        if let d = try? Data(contentsOf: file), let k = try? HostServer.Identity(rawRepresentation: d) { return k }
        let k = HostServer.Identity()
        FileManager.default.createFile(atPath: file.path, contents: k.rawRepresentation, attributes: [.posixPermissions: 0o600])
        return k
    }()

    static var name: String { Host.current().localizedName ?? "Mac" }

    static var sharing: SharingSettings { get { load("sharing") ?? .init() } set { save(newValue, "sharing") } }
    static var connection: ConnectionSettings { get { load("connection") ?? .init() } set { save(newValue, "connection") } }
    private static func load<T: Decodable>(_ name: String) -> T? {
        (try? Data(contentsOf: folder.appending(path: name + ".json"))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private static func save<T: Encodable>(_ v: T, _ name: String) { try? JSONEncoder().encode(v).write(to: folder.appending(path: name + ".json"), options: .atomic) }

    static var computers: [Computer] {
        get { (try? Data(contentsOf: folder.appending(path: "computers.json"))).flatMap { try? JSONDecoder().decode([Computer].self, from: $0) } ?? [] }
        set { try? JSONEncoder().encode(newValue).write(to: folder.appending(path: "computers.json"), options: .atomic) }
    }

    static var phones: [Phone] {
        get { (try? Data(contentsOf: folder.appending(path: "phones.json"))).flatMap { try? JSONDecoder().decode([Phone].self, from: $0) } ?? [] }
        set { try? JSONEncoder().encode(newValue).write(to: folder.appending(path: "phones.json"), options: .atomic) }
    }
}

enum Addresses {
    /// The local name, then every IPv4 address, which includes Tailscale's.
    static var all: [String] {
        var out: [String] = [], list: UnsafeMutablePointer<ifaddrs>?
        let name = ProcessInfo.processInfo.hostName
        if name.hasSuffix(".local") { out.append(name) }
        guard getifaddrs(&list) == 0 else { return out }
        defer { freeifaddrs(list) }
        for i in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let a = i?.pointee, let addr = a.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  Int32(a.ifa_flags) & IFF_LOOPBACK == 0, Int32(a.ifa_flags) & IFF_UP != 0 else { continue }
            var b = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &b, socklen_t(b.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(decoding: b.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !s.hasPrefix("169.254."), !out.contains(s) { out.append(s) }
        }
        return out
    }
}
