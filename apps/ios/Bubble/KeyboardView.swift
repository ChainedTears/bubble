import SwiftUI
import UIKit

/// Brings up the keyboard and passes on what is typed, from the screen or
/// from a real keyboard.
struct KeyboardView: UIViewRepresentable {
    let session: SessionController
    @Binding var shown: Bool

    func makeUIView(context: Context) -> Catcher { Catcher(session) { shown = false } }
    func updateUIView(_ v: Catcher, context: Context) {
        v.wantsPanel = shown
        // After this update, since it changes focus.
        DispatchQueue.main.async { v.refresh() }
    }

    final class Catcher: UIView, UIKeyInput {
        private let session: SessionController
        private let onHide: () -> Void
        var wantsPanel = false
        private var panelUp = false
        private lazy var bar = UIHostingController(rootView: KeyBar(session: session, hide: onHide))
        private let empty = UIView()

        init(_ s: SessionController, hidden: @escaping () -> Void) {
            session = s; onHide = hidden
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        override var canBecomeFirstResponder: Bool { true }
        /// Focused all the time so that a real keyboard always works; the
        /// on-screen one is swapped for nothing until it is asked for.
        override var inputView: UIView? { wantsPanel ? nil : empty }
        override var inputAccessoryView: UIView? {
            guard wantsPanel else { return nil }
            bar.view.backgroundColor = .clear
            bar.safeAreaRegions = []
            bar.view.frame = CGRect(x: 0, y: 0, width: 100, height: 54)
            bar.view.autoresizingMask = .flexibleWidth
            return bar.view
        }

        func refresh() {
            if !isFirstResponder { becomeFirstResponder() }
            if panelUp != wantsPanel { panelUp = wantsPanel; reloadInputViews() }
        }
        override func didMoveToWindow() { if window != nil { becomeFirstResponder() } }

        var hasText: Bool { true }
        var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
        var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
        var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
        var smartDashesType: UITextSmartDashesType { get { .no } set {} }
        func insertText(_ t: String) { session.type(t) }
        func deleteBackward() { session.tap(0x2A) }

        private func keys(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
            presses.filter { p in
                guard let k = p.key, k.keyCode.rawValue > 0 else { return true }
                session.key(UInt16(k.keyCode.rawValue), down: down)
                return false
            }
        }
        override func pressesBegan(_ p: Set<UIPress>, with e: UIPressesEvent?) {
            let rest = keys(p, down: true); if !rest.isEmpty { super.pressesBegan(rest, with: e) }
        }
        override func pressesEnded(_ p: Set<UIPress>, with e: UIPressesEvent?) {
            let rest = keys(p, down: false); if !rest.isEmpty { super.pressesEnded(rest, with: e) }
        }
        override func pressesCancelled(_ p: Set<UIPress>, with e: UIPressesEvent?) {
            let rest = keys(p, down: false); if !rest.isEmpty { super.pressesCancelled(rest, with: e) }
        }
    }
}

/// The keys an iPhone keyboard lacks. Modifiers stay on until the next key.
private struct KeyBar: View {
    let session: SessionController
    let hide: () -> Void

    private var modifiers: [(label: String, name: String, usage: UInt16)] {
        session.system == .mac
            ? [("⌘", "Command", 0xE3), ("⌥", "Option", 0xE2), ("⌃", "Control", 0xE0), ("⇧", "Shift", 0xE1)]
            : [("ctrl", "Control", 0xE0), ("alt", "Alt", 0xE2), ("super", "Super", 0xE3), ("⇧", "Shift", 0xE1)]
    }

    var body: some View {
        HStack(spacing: 0) {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                key("esc", "Escape") { session.tap(0x29) }
                key("tab", "Tab") { session.tap(0x2B) }
                ForEach(modifiers, id: \.usage) { m in
                    let on = session.heldModifiers.contains(m.usage)
                    key(m.label, m.name, on: on) {
                        if on { session.heldModifiers.remove(m.usage) } else { session.heldModifiers.insert(m.usage) }
                    }
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                key("←", "Left") { session.tap(0x50) }
                key("↓", "Down") { session.tap(0x51) }
                key("↑", "Up") { session.tap(0x52) }
                key("→", "Right") { session.tap(0x4F) }
                key("paste", "Send this iPhone's clipboard") { session.paste() }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
            // Always in reach: the keyboard covers the session's own controls.
            Button(action: hide) {
                Image(systemName: "keyboard.chevron.compact.down").foregroundStyle(Theme.paper)
                    .frame(width: 46, height: 40).background(Theme.ink, in: .rect(cornerRadius: 11))
            }
            .buttonStyle(PressableStyle()).accessibilityLabel("Hide keyboard").padding(.horizontal, 8)
        }
    }

    private func key(_ label: String, _ name: String, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group { if label == "⇧" { Image(systemName: "shift") } else { Text(label) } }.font(Theme.sans(16).weight(.medium)).foregroundStyle(on ? Color.black : Theme.ink)
                .frame(minWidth: 40, minHeight: 40).padding(.horizontal, 5)
                .background(on ? Theme.yellow : Theme.card, in: .rect(cornerRadius: 11))
        }
        .buttonStyle(PressableStyle()).accessibilityLabel(name)
    }
}
