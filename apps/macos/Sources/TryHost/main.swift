import BubbleKit
import CoreImage
import CryptoKit
import Foundation

// Connects to a host as a phone would, for testing. Moves the pointer but
// never clicks or types.
// Usage: TryHost <identity file> <link> <output folder> <seconds> <width>x<height>[@fps] ...
// Sizes after the first are switched to in turn, as folding a phone does.
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count > 5, let link = URL(string: args[2]), let invite = PairingInvite(url: link), let seconds = Double(args[4]) else {
    print("usage: TryHost <identity file> <link> <output folder> <seconds> <width>x<height>[@fps] ..."); exit(2)
}
let file = URL(filePath: args[1]), folder = URL(filePath: args[3])
let known = (try? Data(contentsOf: file)).flatMap { try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
let me = known ?? .init()
if known == nil { FileManager.default.createFile(atPath: file.path, contents: me.rawRepresentation, attributes: [.posixPermissions: 0o600]) }

final class Watch: @unchecked Sendable {
    let lock = NSLock()
    var arrived = 0, shown = 0, bytes = 0, keys = 0, failures = 0, size = "", newest: CVPixelBuffer?, cursors = 0, closed = false, times: [Double] = []
    func with<T>(_ f: (Watch) -> T) -> T { lock.withLock { f(self) } }
}
let w = Watch()
let decode = DispatchQueue(label: "decode")
let session: ClientSession
do {
    session = try await ClientSession.connect(to: .init(addresses: invite.addresses, port: invite.port, hostKey: invite.hostKey, secret: known == nil ? invite.secret : nil),
                                              identity: me, name: "Test on a Mac")
} catch { print("could not connect: \(error)"); exit(1) }
print("connected to \(session.hostName) at \(session.address)")
let decoder = VideoDecoder(codec: .hevc, output: { image in
    w.with { $0.shown += 1; $0.newest = image; $0.times.append(ProcessInfo.processInfo.systemUptime)
        $0.size = "\(CVPixelBufferGetWidth(image))x\(CVPixelBufferGetHeight(image))" }
}, failed: { w.with { $0.failures += 1 }; session.send(.requestKeyframe) })

func request(_ s: String) -> StreamRequest {
    let p = s.split(whereSeparator: { "x@".contains($0) }).compactMap { Int($0) }
    return StreamRequest(width: p[0], height: p[1], scale: 2, frameRate: p.count > 2 ? p[2] : 120, bitrate: 40_000_000, codec: .hevc)
}
var handlers = ClientSession.Handlers()
handlers.frame = { f in
    w.with { $0.arrived += 1; $0.bytes += f.data.count; $0.keys += f.keyframe ? 1 : 0 }
    decode.async { decoder.decode(f.data, keyframe: f.keyframe) }
}
handlers.cursor = { _ in w.with { $0.cursors += 1 } }
handlers.message = { m in
    switch m {
    case .cursorImage(let png, let cw, let ch, let x, let y):
        print("  cursor picture \(cw)x\(ch), hot spot \(x),\(y), \(png.count) bytes"); try? png.write(to: folder.appending(path: "cursor.png"))
    default: print("  host says: \(m)")
    }
}
handlers.closed = { w.with { $0.closed = true }; print("  connection closed") }

/// Game mode, for game-test.sh: the pointer into a corner, against the edge, and then a turn for a game to add up.
func game() async {
    func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    func save(_ name: String) {
        guard let image = w.with({ $0.newest }) else { return }
        try? CIContext().writePNGRepresentation(of: CIImage(cvPixelBuffer: image), to: folder.appending(path: name), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
    session.send(.game(on: true)); await pause(1)
    session.move(dx: -300, dy: -100); await pause(0.2)
    session.move(dx: 50, dy: 20); await pause(0.7); save("pointer.png")
    for _ in 0..<100 { session.move(dx: 20, dy: 0); await pause(0.005) }
    await pause(0.7); save("edge.png"); print("game: at the edge")
    await pause(6)
    for _ in 0..<300 { session.move(dx: 7, dy: -3); await pause(0.004) }
    await pause(2)
    session.send(.game(on: false)); await pause(1)
}

/// For lock-test.sh: a picture every two seconds, and whether video still comes.
func watch() async {
    for i in 0..<(Int(ProcessInfo.processInfo.environment["WATCH"] ?? "") ?? 7) {
        for n in 0..<100 where !w.with({ $0.closed }) { session.move(dx: n < 50 ? 2 : -2, dy: 0); try? await Task.sleep(for: .milliseconds(20)) }
        w.with { w in
            print("watch \(i): \(w.closed ? "CLOSED" : "open"), \(w.arrived) frames, \(w.cursors) pointer updates"); w.arrived = 0; w.cursors = 0
            if let image = w.newest { try? CIContext().writePNGRepresentation(of: CIImage(cvPixelBuffer: image), to: folder.appending(path: String(format: "watch-%02d.png", i)), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) }
        }
    }
}

for (i, size) in args.dropFirst(5).enumerated() {
    let r = request(size)
    if i == 0 { session.start(r, handlers: handlers) } else { session.send(.start(request: r)) }
    try? await Task.sleep(for: .seconds(2.5))
    w.with { $0.arrived = 0; $0.shown = 0; $0.bytes = 0; $0.keys = 0; $0.cursors = 0; $0.times = [] }
    // Circles, so that the pointer always moves without going anywhere.
    if ProcessInfo.processInfo.environment["WATCH"] != nil { await watch(); break }
    if ProcessInfo.processInfo.environment["GAME"] != nil { await game(); break }
    let start = Date()
    var n = 0.0
    while Date().timeIntervalSince(start) < seconds, !w.with({ $0.closed }) {
        n += 1
        session.move(dx: 6 * cos(n / 20), dy: 6 * sin(n / 20))
        try? await Task.sleep(for: .milliseconds(8))
    }
    let t = Date().timeIntervalSince(start), d = session.delivery
    w.with { w in
        let gaps = zip(w.times.dropFirst(), w.times).map { ($0 - $1) * 1000 }.sorted()
        print(String(format: "%@: %.0f arrived, %.0f shown a second, decoded as %@, %.1f Mbit/s, %d keyframes, %d failures, %d pointer updates",
                     size, Double(w.arrived) / t, Double(w.shown) / t, w.size, Double(w.bytes) * 8 / t / 1e6, w.keys, w.failures, w.cursors))
        if !gaps.isEmpty { print(String(format: "  between frames: median %.1f ms, 95%% %.1f ms, longest %.1f ms; packets lost so far %d of %d", gaps[gaps.count / 2], gaps[gaps.count * 95 / 100], gaps.last!, d.sent - d.received, d.sent)) }
        if let image = w.newest {
            let c = CIImage(cvPixelBuffer: image)
            try? CIContext().writePNGRepresentation(of: c, to: folder.appending(path: "frame-\(i).png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }
    if w.with({ $0.closed }) { exit(1) }
}
session.end()
try? await Task.sleep(for: .milliseconds(300))
