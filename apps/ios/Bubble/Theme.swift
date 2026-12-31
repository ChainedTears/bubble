import SwiftUI

/// Paper and ink, a serif voice, and one yellow marker.
enum Theme {
    static let paper = dynamic(light: 0xFBF9F5, dark: 0x000000)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x131313)
    static let ink = dynamic(light: 0x191615, dark: 0xF6F4EF)
    static let mute = dynamic(light: 0x6E655E, dark: 0xA3A3A3)
    static let line = dynamic(light: 0xE6DDD1, dark: 0x2B2B2B)
    static let yellow = dynamic(light: 0xF6C744, dark: 0xF8CF57)
    static let pink = dynamic(light: 0xE58BA3, dark: 0xF0A3B5)

    static func serif(_ size: CGFloat, relativeTo style: Font.TextStyle = .title) -> Font {
        .custom("Source Serif 4", size: size, relativeTo: style)
    }
    static func sans(_ size: CGFloat, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Instrument Sans", size: size, relativeTo: style)
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        func color(_ v: UInt32) -> UIColor {
            UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        return Color(UIColor { color($0.userInterfaceStyle == .dark ? dark : light) })
    }
}

/// Cream on ink or ink on cream, squashing a little when pressed.
struct SolidButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(17).weight(.semibold))
            .foregroundStyle(Theme.paper)
            .padding(.horizontal, 20).padding(.vertical, 13)
            .background(Theme.ink, in: .rect(cornerRadius: 12))
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.5), value: configuration.isPressed)
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.5), value: configuration.isPressed)
    }
}
