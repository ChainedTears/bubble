import BubbleKit
import GameController

/// Passes on up to four gamepads connected to the phone.
@MainActor
final class PhoneGamepads {
    private let send: (GamepadState?, UInt8) -> Void
    private let changed: (Int) -> Void
    private var pads: [GCController?] = [nil, nil, nil, nil]
    private var observers: [any NSObjectProtocol] = []
    private var timer: Timer?

    init(send: @escaping (GamepadState?, UInt8) -> Void, changed: @escaping (Int) -> Void) {
        self.send = send; self.changed = changed
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.look() }
            })
        }
        look()
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        timer?.invalidate()
        for (i, p) in pads.enumerated() where p != nil { p?.extendedGamepad?.valueChangedHandler = nil; send(nil, UInt8(i)) }
        pads = [nil, nil, nil, nil]
    }

    private func look() {
        let now = GCController.controllers().filter { $0.extendedGamepad != nil }
        for i in pads.indices { if let p = pads[i], !now.contains(p) { pads[i] = nil; for _ in 0..<3 { send(nil, UInt8(i)) } } }
        for c in now where !pads.contains(c) {
            guard let i = pads.firstIndex(of: nil) else { break }
            pads[i] = c
            c.playerIndex = GCControllerPlayerIndex(rawValue: i) ?? .index1
            // These buttons go to the game, not to iOS.
            for b in [c.extendedGamepad?.buttonHome, c.extendedGamepad?.buttonMenu, c.extendedGamepad?.buttonOptions] { b?.preferredSystemGestureState = .disabled }
            c.extendedGamepad?.valueChangedHandler = { [weak self] g, _ in MainActor.assumeIsolated { self?.send(Self.state(g), UInt8(i)) } }
        }
        let count = pads.compactMap(\.self).count
        changed(count)
        timer?.invalidate()
        // Repeated, in case an update was lost.
        timer = count == 0 ? nil : .scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (i, p) in self.pads.enumerated() { if let g = p?.extendedGamepad { self.send(Self.state(g), UInt8(i)) } }
            }
        }
    }

    private static func state(_ g: GCExtendedGamepad) -> GamepadState {
        var s = GamepadState()
        let all: [(GamepadState.Button, GCControllerButtonInput?)] = [
            (.a, g.buttonA), (.b, g.buttonB), (.x, g.buttonX), (.y, g.buttonY), (.leftShoulder, g.leftShoulder), (.rightShoulder, g.rightShoulder),
            (.select, g.buttonOptions), (.start, g.buttonMenu), (.home, g.buttonHome), (.leftStick, g.leftThumbstickButton), (.rightStick, g.rightThumbstickButton),
            (.up, g.dpad.up), (.down, g.dpad.down), (.left, g.dpad.left), (.right, g.dpad.right),
        ]
        for (b, input) in all { s.set(b, input?.isPressed == true) }
        s.leftX = GamepadState.axis(g.leftThumbstick.xAxis.value); s.leftY = GamepadState.axis(-g.leftThumbstick.yAxis.value)
        s.rightX = GamepadState.axis(g.rightThumbstick.xAxis.value); s.rightY = GamepadState.axis(-g.rightThumbstick.yAxis.value)
        s.leftTrigger = GamepadState.trigger(g.leftTrigger.value); s.rightTrigger = GamepadState.trigger(g.rightTrigger.value)
        return s
    }
}
