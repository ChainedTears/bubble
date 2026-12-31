import BubbleKit
import Combine
import CoreImage.CIFilterBuiltins
import ServiceManagement
import SwiftUI

enum Look {
    static let paper = dynamic(0xFBF9F5, 0x0B0B0B), ink = dynamic(0x191615, 0xF6F4EF), mute = dynamic(0x6E655E, 0xA3A3A3)
    static let line = dynamic(0xE6DDD1, 0x2B2B2B), yellow = dynamic(0xF6C744, 0xF8CF57)
    static let pink = dynamic(0xE58BA3, 0xF0A3B5)
    static func serif(_ s: CGFloat) -> Font { .custom("Source Serif 4", size: s) }
    static func sans(_ s: CGFloat) -> Font { .custom("Instrument Sans", size: s) }
    private static func dynamic(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255, alpha: 1)
        })
    }
}

struct MainView: View {
    @Environment(HostController.self) private var host
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    private let tick = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    /// Which of the two things this Mac can be is on show. It is always both.
    @AppStorage("connecting") private var connecting = false
    @Namespace private var marker
    @AppStorage("showSettings") private var adjusting = false

    private var headline: String {
        if let who = host.connected { return "\(who) is connected" }
        if !host.ready { return "Two quick things first" }
        return host.phones.isEmpty ? "Reach this Mac from your iPhone or another computer." : "Ready when you are."
    }

    private func word(_ title: String, _ mine: Bool) -> some View {
        Button { withAnimation(.spring(duration: 0.45, bounce: 0.3)) { connecting = mine } } label: {
            Text(title).font(Look.serif(38)).tracking(-0.6).foregroundStyle(connecting == mine ? Look.ink : Look.mute.opacity(0.55))
                .padding(.bottom, 8)
                .overlay(alignment: .bottom) {
                    if connecting == mine {
                        Boiling { seed in
                            Wobbly(base: MarkerLine(), seed: seed, amount: 0.7).stroke(Look.yellow, style: .init(lineWidth: 5, lineCap: .round, lineJoin: .round))
                        }
                        .frame(height: 8).padding(.horizontal, -3).matchedGeometryEffect(id: "marker", in: marker).accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain).accessibilityAddTraits(connecting == mine ? .isSelected : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .firstTextBaseline, spacing: 24) { word("Share", false); word("Connect", true)
                Spacer(minLength: 0)
                Button("Settings", systemImage: "slider.horizontal.3") { adjusting = true }
                    .labelStyle(.iconOnly).buttonStyle(.plain).font(.system(size: 17)).foregroundStyle(Look.mute).help("Settings")
            }
            if connecting { ComputersView() } else { sharing }
        }
        .font(Look.sans(15)).foregroundStyle(Look.ink).tint(Look.yellow)
        .padding(32).padding(.top, 8)
        .frame(width: 440, alignment: .leading)
        .background(Look.paper)
        .sheet(isPresented: $adjusting) {
            SettingsPage().safeAreaInset(edge: .bottom, spacing: 0) {
                HStack { Spacer(); Button("Done") { adjusting = false }.buttonStyle(Solid()).keyboardShortcut(.defaultAction) }.padding(16).background(Look.paper)
            }
        }
        .onReceive(tick) { _ in if !host.ready { host.refreshPermissions() } }
    }

    /// Host mode.
    private var sharing: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(headline).foregroundStyle(Look.mute)
            if host.listening == .failed {
                Text("Another program is using Bubble's network port. Quit it, then reopen Bubble.").foregroundStyle(.red)
            }
            if let p = host.problem { Text(p).foregroundStyle(.red) }
            if host.connected != nil { FileDrop() }
            if !host.ready { permissions } else { pairing }
            if !host.phones.isEmpty { phones }
            Divider().overlay(Look.line)
            Toggle("Open at login", isOn: $atLogin)
                .onChange(of: atLogin) { _, on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                    catch { atLogin = SMAppService.mainApp.status == .enabled }
                }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 14) {
            row("Screen Recording", "So your other devices can see this Mac.", host.canCapture) {
                CGRequestScreenCaptureAccess()
                open("Privacy_ScreenCapture")
            }
            row("Accessibility", "So it can move the pointer and type.", host.canControl) {
                CGRequestPostEventAccess()
                open("Privacy_Accessibility")
            }
            Text("macOS may ask you to reopen Bubble afterwards.").font(Look.sans(13)).foregroundStyle(Look.mute)
        }
    }

    private func row(_ title: String, _ why: String, _ done: Bool, _ allow: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Look.serif(20))
                Text(why).font(Look.sans(13)).foregroundStyle(Look.mute)
            }
            Spacer()
            if done { Label("Allowed", systemImage: "checkmark") } else { Button("Allow", action: allow).buttonStyle(Solid()) }
        }
    }

    @ViewBuilder private var pairing: some View {
        if let v = host.invite {
            VStack(alignment: .leading, spacing: 12) {
                QRCode(text: v.url.absoluteString).frame(width: 260, height: 260).padding(14)
                    .background(.white, in: .rect(cornerRadius: 18))
                Text("Scan this with Bubble on your iPhone, or type this on another computer:").foregroundStyle(Look.mute)
                if let t = v.typed { Text(t).font(.system(size: 19, weight: .semibold, design: .monospaced)).textSelection(.enabled) }
                Text("It works once, for five minutes. After that the device can always connect.").font(Look.sans(13)).foregroundStyle(Look.mute)
                Button("Cancel") { host.cancelInvite() }.buttonStyle(.plain).underline()
            }
            .task(id: v.secret) { try? await Task.sleep(for: .seconds(300)); if !Task.isCancelled { host.cancelInvite() } }
        } else {
            HStack(spacing: 12) {
                Button(host.phones.isEmpty ? "Show the code" : "Add another device") { _ = host.makeInvite() }.buttonStyle(Solid())
                if host.connected != nil { Button("Disconnect") { host.disconnect() }.buttonStyle(.plain).underline() }
            }
        }
    }

    private var phones: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(host.phones) { p in
                HStack {
                    Text(p.name).font(Look.serif(20))
                    Spacer()
                    Button("Forget") { host.forget(p) }.buttonStyle(.plain).foregroundStyle(Look.mute).underline()
                }
            }
        }
    }

    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

/// Files dropped here, or anywhere on the window, go to the phone.
private struct FileDrop: View {
    @Environment(HostController.self) private var host
    @State private var over = false

    private var line: String {
        guard let t = host.transfer else { return "Drop files here to send them across." }
        return switch t.state {
        case .moving: "\(t.name), \(Int(t.fraction * 100))%"
        case .done: t.incoming ? "\(t.name) is in Downloads" : "\(t.name) is there"
        case .failed: "\(t.name) didn't make it. Try again."
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(line).foregroundStyle(Look.mute).multilineTextAlignment(.center).contentTransition(.opacity)
            Button("Choose files") { host.chooseFiles() }.buttonStyle(.plain).underline()
        }
        .frame(maxWidth: .infinity).padding(22)
        .background(over ? Look.yellow.opacity(0.35) : .clear, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(over ? Look.yellow : Look.line, style: .init(lineWidth: 2, dash: [7, 6])) }
        .scaleEffect(over ? 1.02 : 1).animation(.spring(duration: 0.3, bounce: 0.4), value: over)
        .dropDestination(for: URL.self) { urls, _ in host.send(urls); return true } isTargeted: { over = $0 }
    }
}

struct Solid: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(Look.sans(15).weight(.semibold)).foregroundStyle(Look.paper)
            .padding(.horizontal, 16).padding(.vertical, 9).background(Look.ink, in: .rect(cornerRadius: 10))
            .scaleEffect(c.isPressed ? 0.95 : 1).animation(.spring(duration: 0.25, bounce: 0.5), value: c.isPressed)
    }
}

private struct QRCode: View {
    let text: String
    var body: some View {
        let f = CIFilter.qrCodeGenerator()
        let _ = f.message = Data(text.utf8)
        if let i = f.outputImage, let c = CIContext().createCGImage(i, from: i.extent) {
            Image(decorative: c, scale: 1).interpolation(.none).resizable().accessibilityLabel("Pairing code")
        }
    }
}
