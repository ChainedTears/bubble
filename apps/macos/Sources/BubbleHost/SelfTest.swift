import AppKit
import BubbleKit
import CoreMedia
import SwiftUI

/// Checks the real display, capture, encoder and pointer without a phone, in
/// about 15 seconds. The phone's display is added beside the Mac's own, which
/// are left as they are. Writes a report to `path`.
@MainActor
enum SelfTest {
    private final class Stats: @unchecked Sendable {
        let lock = NSLock()
        var latency: [Double] = [], bytes = 0, keys = 0
        func add(_ data: Data, _ key: Bool, _ ms: UInt32) {
            let now = UInt32(truncatingIfNeeded: Int64(CMClock.hostTimeClock.time.seconds * 1000))
            lock.withLock { latency.append(Double(now &- ms)); bytes += data.count; keys += key ? 1 : 0 }
        }
    }

    static func run(_ path: String) async {
        var report = ""
        func say(_ s: String) { report += s + "\n"; try? report.write(toFile: path, atomically: true, encoding: .utf8) }
        say("capture \(CGPreflightScreenCaptureAccess()), control \(CGPreflightPostEventAccess())")
        do {
            let phone = try PhoneDisplay(mirroring: false)
            for (w, h, fps, codec) in [(1398, 2034, 120, StreamRequest.Codec.hevc), (2852, 2006, 120, .hevc), (2852, 2006, 120, .h264)] {
                let r = StreamRequest(width: w, height: h, scale: 2, frameRate: fps, bitrate: 60_000_000, codec: codec)
                let stats = Stats()
                let source = try await ScreenSource.start(on: phone, r, output: { stats.add($0, $1, $2) }) { say2 in print(say2) }
                let b = CGDisplayBounds(phone.id), mode = CGDisplayCopyDisplayMode(phone.id)
                say("\(codec) \(w)x\(h): bounds \(b), pixels \(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) at \(mode?.refreshRate ?? 0) Hz")
                let (window, dot) = movingWindow(on: phone.id)
                try await Task.sleep(for: .seconds(1))
                stats.lock.withLock { stats.latency = []; stats.bytes = 0 }
                let before = dot.ticks
                try await Task.sleep(for: .seconds(4))
                say("  drawn \((dot.ticks - before) / 4) times a second")
                let (l, bytes, keys) = stats.lock.withLock { (stats.latency.sorted(), stats.bytes, stats.keys) }
                if l.isEmpty { say("  no frames") } else {
                    say("  \(l.count / 4) frames a second, screen to encoded: median \(l[l.count / 2]) ms, 95% \(l[l.count * 95 / 100]) ms, \(bytes * 8 / 4_000_000) Mbit/s, \(keys) keyframes")
                }
                dot.end()
                window.close()
                if w == 1398 {
                    let was = CGEvent(source: nil)?.location ?? .zero, input = Input(display: phone.id)
                    input.center()
                    try await Task.sleep(for: .milliseconds(100))
                    let a = input.pointer
                    input.move(dx: 50, dy: -30)
                    try await Task.sleep(for: .milliseconds(100))
                    let c = input.pointer
                    say("  pointer moved by \(c.x - a.x), \(c.y - a.y) (asked for 50, -30); cursor image \(NSCursor.currentSystem != nil)")
                    CGWarpMouseCursorPosition(was)
                }
                await source.stop()
            }
        } catch { say("failed: \(error)") }
        say("done")
    }

    /// Mirrors the phone's display on the Mac's own for about 12 seconds, folded
    /// and then open, and reports what each of the Mac's screens is doing.
    static func mirror(_ path: String) async {
        var report = ""
        func say(_ s: String) { report += s + "\n"; try? report.write(toFile: path, atomically: true, encoding: .utf8) }
        func screens(_ when: String) {
            var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
            CGGetOnlineDisplayList(16, &ids, &n)
            for d in ids.prefix(Int(n)) {
                let m = CGDisplayCopyDisplayMode(d)
                say("\(when): screen \(d) vendor \(CGDisplayVendorNumber(d)) active \(CGDisplayIsActive(d)) asleep \(CGDisplayIsAsleep(d)) main \(CGDisplayIsMain(d)) mirrors \(CGDisplayMirrorsDisplay(d)) bounds \(CGDisplayBounds(d)) mode \(m?.pixelWidth ?? 0)x\(m?.pixelHeight ?? 0)@\(m?.refreshRate ?? 0)")
            }
        }
        screens("before")
        do {
            let phone = try PhoneDisplay()
            for (w, h) in [(2852, 2006), (1398, 2034), (2852, 2006)] {
                let r = StreamRequest(width: w, height: h, scale: 2, frameRate: 120, bitrate: 60_000_000, codec: .hevc)
                let t = Date()
                let source = try await ScreenSource.start(on: phone, r, output: { _, _, _ in }) { _ in }
                say("ready after \(Int(Date().timeIntervalSince(t) * 1000)) ms")
                for i in 1...2 { try await Task.sleep(for: .seconds(1.7)); screens("\(w)x\(h) #\(i)") }
                await source.stop()
            }
        } catch { say("failed: \(error)") }
        try? await Task.sleep(for: .seconds(2))
        screens("after")
        say("done")
    }

    /// A dot moved once per refresh of the phone's display.
    private final class Dot: NSView {
        private(set) var ticks = 0
        private let dot = CALayer()
        private var link: CADisplayLink?
        func begin() {
            wantsLayer = true
            layer?.backgroundColor = NSColor.white.cgColor
            dot.backgroundColor = NSColor.systemYellow.cgColor
            dot.frame.size = CGSize(width: 160, height: 160)
            dot.cornerRadius = 80
            layer?.addSublayer(dot)
            let l = displayLink(target: self, selector: #selector(step))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 100, maximum: 120, preferred: 120)
            l.add(to: .main, forMode: .common)
            link = l
        }
        func end() { link?.invalidate() }
        @objc private func step(_ l: CADisplayLink) {
            ticks += 1
            let t = l.targetTimestamp
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.position = CGPoint(x: bounds.midX * (1 + 0.7 * sin(t * 2)), y: bounds.midY * (1 + 0.7 * cos(t * 1.4)))
            CATransaction.commit()
        }
    }

    private static func movingWindow(on id: CGDirectDisplayID) -> (NSWindow, Dot) {
        let b = CGDisplayBounds(id), mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let dot = Dot()
        w.contentView = dot
        w.setFrame(NSRect(x: b.minX, y: mainHeight - b.maxY, width: b.width, height: b.height), display: true)
        w.orderFrontRegardless()
        dot.begin()
        return (w, dot)
    }
}

extension SelfTest {
    /// Client mode against `--demo` in another process: pairs, connects, moves, types.
    static func client(_ link: String, _ folder: String) async {
        let all = Computers(demo: true)
        func until(_ what: String, _ ok: () -> Bool) async {
            for _ in 0..<100 where !ok() { try? await Task.sleep(for: .milliseconds(100)) }
            print("CLIENT", ok() ? "ok" : "FAILED", what)
        }
        all.add("not a code"); print("CLIENT", all.adding)
        all.add(link)
        await until("added") { all.all.count == 1 && all.adding == .no }
        guard let c = all.all.first else { print("CLIENT", all.adding); return }
        let w = all.open(c)
        shot(w, "\(folder)/client-waiting.png")
        await until("live") { w.phase == .live && w.screen.sink.count > 10 }
        try? await Task.sleep(for: .seconds(2))
        let size = w.screen.bounds.size
        func mouse(_ t: NSEvent.EventType, _ x: Double, _ y: Double, _ clicks: Int = 0) {
            let e = NSEvent.mouseEvent(with: t, location: CGPoint(x: x, y: size.height - y), modifierFlags: [], timestamp: 0, windowNumber: w.window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 0)!
            switch t { case .leftMouseDown: w.screen.mouseDown(with: e); case .leftMouseUp: w.screen.mouseUp(with: e); default: w.screen.mouseMoved(with: e) }
        }
        for i in 0...50 { mouse(.mouseMoved, 100 + Double(i) * 6, 200 + Double(i) * 2); try? await Task.sleep(for: .milliseconds(8)) }
        await until("pointer is where the mouse is, at 400,300") { w.status.contains("pointer 400,300") || w.status.contains("pointer 399,299") }
        mouse(.mouseMoved, -50, 5000) // off the edge, and back
        mouse(.mouseMoved, 250, 260)
        mouse(.leftMouseDown, 250, 260, 2); mouse(.leftMouseUp, 250, 260, 2)
        await until("and after leaving the edge, at 250,260") { w.status.contains("pointer 250,260") || w.status.contains("pointer 249,259") }
        for (down, flags) in [(true, 0x100108), (false, 0x100)] as [(Bool, UInt)] {
            let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: flags), timestamp: 0, windowNumber: w.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!
            w.keyboard?.took(e, anyway: true)
            guard down else { continue }
            for t in [NSEvent.EventType.keyDown, .keyUp] {
                w.keyboard?.took(NSEvent.keyEvent(with: t, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: w.window.windowNumber, context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)!, anyway: true)
            }
        }
        print("CLIENT in front: \(w.window.isKeyWindow) \(NSApp.isActive)")
        // Modes and settings, live.
        await until("offers game mode") { w.abilities.contains(.game) }
        w.set(.game)
        await until("game mode") { w.mode == .game }
        print("CLIENT mouse taken: \(w.held)")
        w.keyboard?.took(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control], timestamp: 0, windowNumber: w.window.windowNumber, context: nil, characters: "g", charactersIgnoringModifiers: "g", isARepeat: false, keyCode: 5)!, anyway: true)
        await until("⌃⌘G goes back, mouse free") { w.mode == .desktop && !w.held }
        all.settings.size = .init(width: 1280, height: 720)
        await until("a chosen resolution") { w.screen.desktop == CGSize(width: 1280, height: 720) }
        all.settings.sound = false
        await until("sound off from the settings") { !w.soundOn }
        var own = all.settings; own.size = nil
        all.all[0].settings = own
        await until("its own settings win") { w.screen.desktop == size }
        let before = w.screen.sink.count
        try? await Task.sleep(for: .seconds(2))
        print("CLIENT \((w.screen.sink.count - before) / 2) frames a second,", w.status)
        shot(w, "\(folder)/client-live.png")
        w.window.setContentSize(CGSize(width: 900, height: 600))
        await until("follows the window's size") { w.screen.desktop == CGSize(width: 900, height: 600) }
        w.window.close()
        try? await Task.sleep(for: .seconds(0.5))
    }
    /// The app's own window as it is on screen.
    private static func shot(_ w: RemoteWindow, _ file: String) {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l", String(w.window.windowNumber), file]
        try? p.run(); p.waitUntilExit()
    }
}
