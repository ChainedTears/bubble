import SwiftUI

@main
struct BubbleApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environment(store)
                .tint(Theme.ink)
                .font(Theme.sans(17))
                .foregroundStyle(Theme.ink)
        }
    }
}
