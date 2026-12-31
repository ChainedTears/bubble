import SwiftUI

/// The app's settings, or one computer's if it has its own.
struct SettingsView: View {
    var computer: Data? = nil
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var store = store
        let own = store.hosts.firstIndex { $0.key != nil && $0.key == computer && $0.settings != nil }
        NavigationStack {
            Form {
                if let own {
                    StreamSections(settings: Binding { store.hosts[own].settings ?? store.settings } set: { store.hosts[own].settings = $0 })
                } else { StreamSections(settings: $store.settings) }
            }
            .paperForm()
            .navigationTitle(own.map { store.hosts[$0].name } ?? "Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", role: .confirm) { dismiss() } } }
        }
    }
}

struct StreamSections: View {
    @Binding var settings: StreamSettings

    var body: some View {
        Section {
            Picker("Resolution", selection: $settings.resolution) {
                Text("Match this iPhone").tag(StreamSettings.Resolution.matchScreen)
                ForEach(StreamSettings.fixedSizes, id: \.self) { size in
                    if case .fixed(let w, let h) = size { Text(verbatim: "\(w) × \(h)").tag(size) }
                }
            }
            Picker("Text and icon size", selection: $settings.scale) {
                Text("Small").tag(1.5); Text("Medium").tag(2.0); Text("Large").tag(3.0)
            }
            Picker("Frame rate", selection: $settings.frameRate) {
                ForEach([30, 60, 120], id: \.self) { Text("\($0) fps").tag($0) }
            }
            LabeledContent("Bitrate") { Text("\(Int(settings.megabits)) Mbps").monospacedDigit() }
            Slider(value: $settings.megabits, in: 5...150, step: 5) { Text("Bitrate") }.tint(Theme.yellow)
            Picker("Codec", selection: $settings.codec) {
                ForEach(StreamSettings.Codec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        } header: { FormHeader("Picture") }
        Section {
            Toggle("Play the computer's sound", isOn: $settings.playSound)
            Toggle("Share what I copy", isOn: $settings.shareClipboard)
        } header: { FormHeader("Sharing") } footer: {
            Text("What you copy on this iPhone can be pasted on the computer. To stop iOS asking each time, set Paste from Other Apps to Allow for Bubble in the Settings app.")
        }
        .tint(Theme.yellow)
        TrackpadSettings(settings: $settings.trackpad)
    }
}

struct FormHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(Theme.serif(24)).foregroundStyle(Theme.ink).textCase(nil).padding(.bottom, 4)
    }
}

extension View {
    func paperForm() -> some View {
        scrollContentBackground(.hidden).background(Theme.paper).font(Theme.sans(17)).foregroundStyle(Theme.ink)
    }
}
