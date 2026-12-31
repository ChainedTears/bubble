import AppKit
import ServiceManagement
import SwiftUI

@main
enum Main {
    /// --demo [port]: a test pattern on this machine only; needs no permissions.
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--demo") {
            MainActor.assumeIsolated {
                let c = HostController(demo: true)
                c.start(port: args.dropFirst(i + 1).first.flatMap(UInt16.init) ?? 47611)
                Task { @MainActor in
                    while c.invite == nil {
                        try? await Task.sleep(for: .milliseconds(200))
                        if var v = c.makeInvite() {
                            print("INVITE \(v.url)")
                            if let s = Store.demoAppSecret.create() { v.secret = s; print("APPLINK \(v.url)") }
                            fflush(stdout)
                        }
                    }
                }
                withExtendedLifetime(c) { RunLoop.main.run() }
            }
        } else if args.contains("--app-link") {
            guard let u = Store.appLink() else { exit(1) }
            print(u)
        } else if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 {
            MainActor.assumeIsolated { snapshot(args[i + 1]) }
        } else if let i = args.firstIndex(of: "--selftest"), args.count > i + 1 {
            MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.accessory)
                Task { @MainActor in await SelfTest.run(args[i + 1]); exit(0) }
                NSApplication.shared.run()
            }
        } else if let i = args.firstIndex(of: "--mirrortest"), args.count > i + 1 {
            MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.accessory)
                Task { @MainActor in await SelfTest.mirror(args[i + 1]); exit(0) }
                NSApplication.shared.run()
            }
        } else if let i = args.firstIndex(of: "--clienttest"), args.count > i + 2 {
            MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.regular)
                Task { @MainActor in await SelfTest.client(args[i + 1], args[i + 2]); exit(0) }
                NSApplication.shared.run()
            }
        } else { BubbleHostApp.main() }
    }
}

/// Draws the window's two main states to PNG files, to check the design.
@MainActor private func snapshot(_ folder: String) {
    let demo = HostController(demo: true)
    demo.start(port: 47612)
    while demo.makeInvite() == nil { RunLoop.main.run(until: Date() + 0.1) }
    for (name, host) in [("setup", HostController(demo: false)), ("pair", demo)] {
        for dark in [false, true] {
            let v = NSHostingView(rootView: MainView().environment(host).environment(Computers(demo: true)))
            v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            v.frame.size = v.fittingSize
            let w = NSWindow(contentRect: v.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.contentView = v
            RunLoop.main.run(until: Date() + 0.3)
            guard let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: r)
            try? r.representation(using: .png, properties: [:])?.write(to: URL(filePath: "\(folder)/mac-\(name)-\(dark ? "dark" : "light").png"))
        }
    }
    // The settings, both pages, as they are on screen: grouped forms don't draw into a bitmap.
    for (name, connecting, mode) in [("sharing", false, ConnectionSettings.Mode.desktop), ("connecting", true, .desktop), ("game", true, .game)] {
        UserDefaults.standard.set(connecting, forKey: "connecting")
        let all = Computers(demo: true)
        all.settings.mode = mode
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 620), styleMask: .borderless, backing: .buffered, defer: false)
        w.contentView = NSHostingView(rootView: SettingsPage().environment(demo).environment(all))
        w.orderFrontRegardless()
        RunLoop.main.run(until: Date() + 0.8)
        let p = Process()
        p.executableURL = URL(filePath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l", String(w.windowNumber), "\(folder)/mac-settings-\(name).png"]
        try? p.run(); p.waitUntilExit()
        w.close()
    }
}

struct BubbleHostApp: App {
    @State private var host: HostController
    @State private var computers = Computers()
    @NSApplicationDelegateAdaptor private var quit: QuitHandler

    init() {
        UserDefaults.standard.set(false, forKey: "showSettings")
        let h = HostController(demo: false)
        h.start()
        // On from the first run, as a computer is only useful when it can be reached; the window can turn it off.
        if Bundle.main.bundlePath.hasPrefix("/Applications/"), !UserDefaults.standard.bool(forKey: "loginSet") {
            if (try? SMAppService.mainApp.register()) != nil { UserDefaults.standard.set(true, forKey: "loginSet") }
        }
        _host = State(initialValue: h)
        QuitHandler.action = { h.shutDown() }
    }

    var body: some Scene {
        Window("Bubble", id: "main") { MainView().environment(host).environment(computers) }
            .windowStyle(.hiddenTitleBar).windowResizability(.contentSize)
            .commands { CommandGroup(replacing: .appSettings) { SettingsButton().keyboardShortcut(",") } }
        MenuBarExtra("Bubble", systemImage: host.connected == nil ? "bubbles.and.sparkles" : "bubbles.and.sparkles.fill") {
            MenuContent().environment(host).environment(computers)
        }
    }
}

final class QuitHandler: NSObject, NSApplicationDelegate {
    @MainActor static var action: () -> Void = {}
    /// Started with the computer, it stays in the menu bar.
    func applicationDidFinishLaunching(_ n: Notification) {
        let e = NSAppleEventManager.shared().currentAppleEvent
        if e?.eventID == AEEventID(kAEOpenApplication), e?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem) {
            DispatchQueue.main.async { for w in NSApp.windows where w.identifier?.rawValue.contains("main") == true { w.close() } }
        }
    }
    func applicationWillTerminate(_ n: Notification) { Self.action() }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
}

private struct SettingsButton: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showSettings") private var adjusting = false
    var body: some View { Button("Settings…") { openWindow(id: "main"); NSApp.activate(); adjusting = true } }
}

private struct MenuContent: View {
    @Environment(HostController.self) private var host
    @Environment(Computers.self) private var computers
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(host.connected.map { "\($0) is connected" } ?? (host.ready ? "Ready" : "Needs setting up"))
        if host.connected != nil {
            Button("Send files…") { host.chooseFiles() }
            Button("Disconnect") { host.disconnect() }
        }
        if !computers.all.isEmpty {
            Divider()
            ForEach(computers.all) { c in Button("Connect to \(c.name)") { computers.open(c) } }
        }
        Divider()
        Button("Open Bubble") { openWindow(id: "main"); NSApp.activate() }
        SettingsButton()
        Button("Quit Bubble") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
