import AppKit
import BubbleKit
import SwiftUI

/// How this Mac uses other computers. Each computer can have its own.
struct ConnectionSettings: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        /// The pointer is this Mac's own, so it never waits for the network.
        case desktop
        /// The pointer is in the picture and gets the mouse's movement as it is.
        case game
    }
    enum Shortcuts: String, Codable, CaseIterable { case never, fullScreen, always }
    struct Size: Codable, Hashable { var width: Int, height: Int }

    var mode = Mode.desktop
    /// Nil follows the window.
    var size: Size?
    /// Nil is this Mac's own.
    var scale: Double?
    /// Nil is as fast as this Mac's screen.
    var frameRate: Int?
    var megabits = 50.0
    var h264 = false
    var fullScreen = false
    var shortcuts = Shortcuts.fullScreen
    var scrollSpeed = 1.0
    var reverseScrolling = false
    /// In games: without macOS's pointer acceleration, and how fast.
    var rawMouse = true
    var mouseSpeed = 1.0
    var sound = true
    var microphone = false
    var clipboard = true

    static let sizes = [Size(width: 1280, height: 720), Size(width: 1920, height: 1080), Size(width: 2560, height: 1440), Size(width: 3840, height: 2160)]

    init() {}
    /// Whatever an older version didn't save keeps its default.
    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ v: inout T) { if let x = try? c.decodeIfPresent(T.self, forKey: k) { v = x } }
        get(.mode, &mode); get(.megabits, &megabits); get(.h264, &h264); get(.fullScreen, &fullScreen); get(.shortcuts, &shortcuts)
        get(.scrollSpeed, &scrollSpeed); get(.reverseScrolling, &reverseScrolling); get(.rawMouse, &rawMouse); get(.mouseSpeed, &mouseSpeed)
        get(.sound, &sound); get(.microphone, &microphone); get(.clipboard, &clipboard)
        size = try? c.decodeIfPresent(Size.self, forKey: .size)
        scale = try? c.decodeIfPresent(Double.self, forKey: .scale)
        frameRate = try? c.decodeIfPresent(Int.self, forKey: .frameRate)
    }
}

/// What this Mac lets others have.
struct SharingSettings: Codable, Equatable {
    var sound = true
    var clipboard = true
    /// Nil is Downloads.
    var folder: String?
    var place: URL {
        guard let folder, FileManager.default.isWritableFile(atPath: folder) else { return .downloadsDirectory }
        return URL(filePath: folder, directoryHint: .isDirectory)
    }
}

/// The rows about using other computers; for all of them, or for one.
struct ConnectionForm: View {
    @Binding var settings: ConnectionSettings

    var body: some View {
        Section {
            Picker("Mode", selection: $settings.mode) {
                Text("Remote desktop").tag(ConnectionSettings.Mode.desktop)
                Text("Game").tag(ConnectionSettings.Mode.game)
            }
            .pickerStyle(.segmented)
            if settings.mode == .game {
                Toggle("Ignore this Mac's pointer acceleration", isOn: $settings.rawMouse)
                slider("Mouse speed", $settings.mouseSpeed, 0.25...4)
            }
        } header: { Head("Pointer") } footer: {
            Note(settings.mode == .desktop ? "The pointer is drawn on this Mac, so it moves at once. ⌃⌘G switches to Game."
                : "The pointer is drawn by the other computer, and games get your mouse's exact movement. Click the picture to begin; ⌃⌘G gives your mouse back.")
        }
        Section {
            Picker("Resolution", selection: $settings.size) {
                Text("Match the window").tag(ConnectionSettings.Size?.none)
                ForEach(ConnectionSettings.sizes, id: \.self) { Text(verbatim: "\($0.width) × \($0.height)").tag(Optional($0)) }
            }
            Picker("Text and icon size", selection: $settings.scale) {
                Text("Like this Mac").tag(Double?.none)
                Text("Small").tag(Optional(1.0)); Text("Medium").tag(Optional(1.5)); Text("Large").tag(Optional(2.0))
            }
            Picker("Frame rate", selection: $settings.frameRate) {
                Text("Match this screen").tag(Int?.none)
                ForEach([30, 60, 120], id: \.self) { Text("\($0) fps").tag(Optional($0)) }
            }
            LabeledContent("Quality") {
                HStack { Slider(value: $settings.megabits, in: 5...150).labelsHidden(); Text("\(Int(settings.megabits)) Mbps").monospacedDigit().frame(width: 74, alignment: .trailing) }
            }
            Picker("Video format", selection: $settings.h264) { Text("HEVC").tag(false); Text("H.264").tag(true) }
            Toggle("Open in full screen", isOn: $settings.fullScreen)
        } header: { Head("Picture") }
        Section {
            Picker("Send ⌘Tab and other macOS shortcuts", selection: $settings.shortcuts) {
                Text("Never").tag(ConnectionSettings.Shortcuts.never)
                Text("In full screen").tag(ConnectionSettings.Shortcuts.fullScreen)
                Text("Always").tag(ConnectionSettings.Shortcuts.always)
            }
            slider("Scrolling speed", $settings.scrollSpeed, 0.25...4)
            Toggle("Scroll the other way", isOn: $settings.reverseScrolling)
        } header: { Head("Keyboard and scrolling") }
        Section {
            Toggle("Play its sound here", isOn: $settings.sound)
            Toggle("Use this Mac's microphone there", isOn: $settings.microphone)
            Toggle("Share the clipboard", isOn: $settings.clipboard)
        } header: { Head("Sharing") }
    }

    private func slider(_ title: String, _ v: Binding<Double>, _ r: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            HStack {
                // Halving and doubling are the same distance.
                Slider(value: Binding { log2(v.wrappedValue) } set: { v.wrappedValue = abs($0) < 0.08 ? 1 : exp2($0) }, in: log2(r.lowerBound)...log2(r.upperBound)).labelsHidden()
                Text(v.wrappedValue, format: .number.precision(.fractionLength(2))).monospacedDigit().frame(width: 74, alignment: .trailing)
            }
        }
    }
}

private struct Head: View {
    let title: String
    init(_ t: String) { title = t }
    var body: some View { Text(title).font(Look.serif(20)).foregroundStyle(Look.ink) }
}
private struct Note: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(Look.sans(12)).foregroundStyle(Look.mute).frame(maxWidth: .infinity, alignment: .leading) }
}

/// The app's settings: for connecting, and for sharing this Mac.
struct SettingsPage: View {
    @Environment(HostController.self) private var host
    @Environment(Computers.self) private var computers
    @AppStorage("connecting") private var connecting = false

    var body: some View {
        @Bindable var host = host
        @Bindable var computers = computers
        VStack(spacing: 0) {
            Picker("", selection: $connecting) { Text("Sharing this Mac").tag(false); Text("Connecting to others").tag(true) }
                .pickerStyle(.segmented).labelsHidden().padding([.horizontal, .top], 20)
            Form {
                if connecting { ConnectionForm(settings: $computers.settings) } else {
                    Section {
                        Toggle("Send this Mac's sound", isOn: $host.sharing.sound)
                        Toggle("Share the clipboard", isOn: $host.sharing.clipboard)
                        LabeledContent("Save files to") {
                            HStack {
                                Text(host.sharing.place.lastPathComponent).foregroundStyle(Look.mute)
                                Button("Change") { choose() }
                            }
                        }
                    } header: { Head("While someone is connected") } footer: { Note("A new folder is used from the next connection on.") }
                }
            }
            .paper()
        }
        .frame(width: 500, height: 620).background(Look.paper)
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true
        p.prompt = "Choose"
        p.begin { r in MainActor.assumeIsolated { if r == .OK, let u = p.url { host.sharing.folder = u.path } } }
    }
}

/// One computer's settings, which are the app's until it gets its own.
struct ComputerSettings: View {
    let key: Data
    @Environment(\.dismiss) private var dismiss
    let computers: Computers

    var body: some View {
        if let n = computers.all.firstIndex(where: { $0.key == key }) {
            VStack(spacing: 0) {
                Form {
                    Section {
                        Toggle("Its own settings", isOn: Binding { computers.all[n].settings != nil } set: { computers.all[n].settings = $0 ? computers.settings : nil })
                    } header: { Head(computers.all[n].name) } footer: { Note(computers.all[n].settings == nil ? "These are used for every computer without its own." : "Only for this computer.") }
                    ConnectionForm(settings: Binding { computers.settings(for: key) } set: { computers.set($0, for: key) })
                }
                .paper()
                HStack { Spacer(); Button("Done") { dismiss() }.buttonStyle(Solid()).keyboardShortcut(.defaultAction) }.padding(16)
            }
            .frame(width: 480, height: 600).background(Look.paper)
        }
    }
}

private extension View {
    func paper() -> some View { formStyle(.grouped).scrollContentBackground(.hidden).font(Look.sans(14)).foregroundStyle(Look.ink).tint(Look.yellow) }
}
