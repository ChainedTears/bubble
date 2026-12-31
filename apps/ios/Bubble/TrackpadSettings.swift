import BubbleKit
import SwiftUI

struct TrackpadSettings: View {
    @Binding var settings: TrackpadEngine.Settings

    var body: some View {
        Section {
            VStack(alignment: .leading) {
                Text("Pointer speed")
                Slider(value: $settings.speed, in: 0.6...3.5) { Text("Pointer speed") }
                    minimumValueLabel: { Image(systemName: "tortoise") } maximumValueLabel: { Image(systemName: "hare") }
            }
            VStack(alignment: .leading) {
                Text("Acceleration")
                Slider(value: $settings.acceleration, in: 0...2) { Text("Acceleration") }
            }
            Toggle("Natural scrolling", isOn: $settings.naturalScrolling)
        } header: { FormHeader("Trackpad") }
        .tint(Theme.yellow)
    }
}
