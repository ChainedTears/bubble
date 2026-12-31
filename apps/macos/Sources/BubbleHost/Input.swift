import AppKit
import BubbleKit
import CoreGraphics

/// Mouse and keyboard, aimed at one display. Main thread only.
@MainActor
final class Input {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var bounds: CGRect { CGDisplayBounds(display) }
    var display: CGDirectDisplayID
    private var buttons: Set<ControlMessage.Button> = []
    private var keys: Set<UInt16> = []
    private var clicks = 1
    private var scrollRest = (x: 0.0, y: 0.0), moveRest = (x: 0.0, y: 0.0)

    init(display: CGDirectDisplayID) { self.display = display }

    /// In the display's own points.
    var pointer: CGPoint {
        let p = CGEvent(source: nil)?.location ?? .zero
        return CGPoint(x: p.x - bounds.minX, y: p.y - bounds.minY)
    }

    func center() { move(to: CGPoint(x: bounds.midX, y: bounds.midY), dx: 0, dy: 0) }

    func move(dx: Double, dy: Double) {
        guard dx != 0 || dy != 0 else { return }
        let p = CGEvent(source: nil)?.location ?? .zero, b = bounds
        move(to: CGPoint(x: min(max(p.x + dx, b.minX), b.maxX - 1), y: min(max(p.y + dy, b.minY), b.maxY - 1)), dx: dx, dy: dy)
    }

    private func move(to p: CGPoint, dx: Double, dy: Double) {
        let (type, button): (CGEventType, CGMouseButton) =
            buttons.contains(.left) ? (.leftMouseDragged, .left) : buttons.contains(.right) ? (.rightMouseDragged, .right)
            : buttons.contains(.middle) ? (.otherMouseDragged, .center) : (.mouseMoved, .left)
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        // Whole numbers here too, and games turn by exactly these.
        moveRest.x += dx; moveRest.y += dy
        let x = moveRest.x.rounded(), y = moveRest.y.rounded()
        moveRest.x -= x; moveRest.y -= y
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64(x))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64(y))
        e.setIntegerValueField(.mouseEventClickState, value: Int64(buttons.isEmpty ? 0 : clicks))
        post(e)
    }

    func scroll(_ dx: Double, _ dy: Double) {
        // Events carry whole pixels; the remainder is kept so slow scrolls still move.
        scrollRest.x += dx; scrollRest.y += dy
        let x = scrollRest.x.rounded(.towardZero), y = scrollRest.y.rounded(.towardZero)
        guard x != 0 || y != 0 else { return }
        scrollRest.x -= x; scrollRest.y -= y
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        post(e)
    }

    func button(_ b: ControlMessage.Button, down: Bool, clicks n: Int) {
        guard buttons.contains(b) != down else { return }
        if down { buttons.insert(b); clicks = min(max(n, 1), 3) } else { buttons.remove(b) }
        let (type, button): (CGEventType, CGMouseButton) = switch b {
        case .left: (down ? .leftMouseDown : .leftMouseUp, .left)
        case .right: (down ? .rightMouseDown : .rightMouseUp, .right)
        case .middle: (down ? .otherMouseDown : .otherMouseUp, .center)
        }
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGEvent(source: nil)?.location ?? .zero, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        post(e)
    }

    func key(_ usage: UInt16, down: Bool) {
        guard let code = KeyMap.mac[usage] else { return }
        if down { keys.insert(usage) } else { keys.remove(usage) }
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.flags = flags(e.flags)
        post(e)
    }

    func text(_ s: String) {
        // Events hold about 20 UTF-16 units; never split a character.
        var part: [UInt16] = []
        for c in s.prefix(10_000) {
            let u = Array(String(c).utf16)
            if part.count + u.count > 20 { type(part); part = [] }
            part += u
        }
        if !part.isEmpty { type(part) }
    }

    private func type(_ units: [UInt16]) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return }
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(e)
        }
    }

    /// Never leave anything held down on a Mac nobody is touching.
    func releaseAll() {
        for b in buttons { button(b, down: false, clicks: clicks) }
        for k in keys { key(k, down: false) }
    }

    private func flags(_ base: CGEventFlags) -> CGEventFlags {
        var f = base.subtracting([.maskShift, .maskControl, .maskAlternate, .maskCommand])
        for (pair, flag) in [([0xE0, 0xE4], CGEventFlags.maskControl), ([0xE1, 0xE5], .maskShift), ([0xE2, 0xE6], .maskAlternate), ([0xE3, 0xE7], .maskCommand)] as [([UInt16], CGEventFlags)]
        where !keys.isDisjoint(with: pair) { f.insert(flag) }
        return f
    }

    private func post(_ e: CGEvent) { e.post(tap: .cghidEventTap) }
}

enum KeyMap {
    static let usage: [CGKeyCode: UInt16] = Dictionary(mac.map { ($1, $0) }) { min($0, $1) }

    /// USB HID keyboard usage to macOS virtual key code.
    static let mac: [UInt16: CGKeyCode] = {
        var m: [UInt16: CGKeyCode] = [:]
        let letters: [CGKeyCode] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        for (i, k) in letters.enumerated() { m[UInt16(0x04 + i)] = k }
        for (i, k) in [18, 19, 20, 21, 23, 22, 26, 28, 25, 29].enumerated() { m[UInt16(0x1E + i)] = CGKeyCode(k) } // 1...9, 0
        // return esc delete tab space - = [ ] \ (non-US #) ; ' ` , . / caps
        for (i, k) in [36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 42, 41, 39, 50, 43, 47, 44, 57].enumerated() { m[UInt16(0x28 + i)] = CGKeyCode(k) }
        for (i, k) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { m[UInt16(0x3A + i)] = CGKeyCode(k) } // F1...F12
        // insert(help) home pageup forward-delete end pagedown right left down up
        for (i, k) in [114, 115, 116, 117, 119, 121, 124, 123, 125, 126].enumerated() { m[UInt16(0x49 + i)] = CGKeyCode(k) }
        for (i, k) in [59, 56, 58, 55, 62, 60, 61, 54].enumerated() { m[UInt16(0xE0 + i)] = CGKeyCode(k) } // modifiers
        return m
    }()
}
