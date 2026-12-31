import XCTest

/// Runs on the iPhone Duo simulator: real touches, at each hinge position.
@MainActor
final class DuoTests: XCTestCase {
    enum Fold: String, CaseIterable {
        case closed, open, book, laptop
        var angle: CGFloat { self == .closed ? 0 : self == .open ? .pi : .pi * 0.6 }
        /// Unfolding from portrait gives landscape, so the laptop pose is a quarter turn on.
        var orientation: UIDeviceOrientation { self == .laptop ? .landscapeLeft : .portrait }
    }
    let app = XCUIApplication()

    override func setUp() async throws { continueAfterFailure = true }

    private func set(_ fold: Fold) throws {
        let hinge = try XCTUnwrap(XCUIDevice.shared.hinge, "needs an iPhone Duo")
        hinge.angle = fold.angle
        Thread.sleep(forTimeInterval: 2)
        XCUIDevice.shared.orientation = fold.orientation
        Thread.sleep(forTimeInterval: 1.5)
        // Moving to the other display takes a moment; wait until the layout holds still.
        guard app.state == .runningForeground else { return }
        var last = CGRect.null, steady = 0
        for _ in 0..<30 where steady < 3 {
            let pad = app.otherElements["Trackpad"], now = pad.exists ? pad.frame : app.frame
            steady = now == last ? steady + 1 : 0
            last = now
            Thread.sleep(forTimeInterval: 0.4)
        }
    }

    /// Waits for the app to report a gesture, rather than reading too early.
    private func expect(_ hint: String, _ fold: Fold, line: UInt = #line) {
        for _ in 0..<10 where state().hint != hint { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(state().hint, hint, "\(fold)", line: line)
    }

    private func keep(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private struct State { var hint: String; var pointer: CGPoint; var window: CGPoint }
    private func state() -> State {
        let v = app.otherElements["Trackpad"].value as? String ?? ""
        let n = v.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        guard n.count == 4 else { XCTFail("unexpected status: \(v)"); return State(hint: v, pointer: .zero, window: .zero) }
        return State(hint: String(v.prefix { $0 != "," }), pointer: CGPoint(x: n[0], y: n[1]), window: CGPoint(x: n[2], y: n[3]))
    }

    func testGesturesAtEveryFold() throws {
        try set(.closed)
        app.launchArguments = ["-practice"]
        app.launch()
        for fold in Fold.allCases {
            try set(fold)
            keep("practice-\(fold)")
            let pad = app.otherElements["Trackpad"]
            XCTAssert(pad.waitForExistence(timeout: 5))
            print("FOLD \(fold): window \(app.frame.size) pad \(pad.frame)")
            func at(_ x: Double, _ y: Double) -> XCUICoordinate { pad.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }

            let start = state()
            at(0.5, 0.5).press(forDuration: 0, thenDragTo: at(0.6, 0.4), withVelocity: .slow, thenHoldForDuration: 0)
            let moved = state()
            XCTAssertGreaterThan(moved.pointer.x, start.pointer.x, "\(fold): pointer follows the finger")
            XCTAssertLessThan(moved.pointer.y, start.pointer.y)
            XCTAssertEqual(moved.window, start.window, "\(fold): moving must not drag")

            at(0.5, 0.5).tap()
            expect("Click", fold)
            // XCTest can't place a two-finger tap on the unfolded landscape screen.
            if fold == .closed { pad.twoFingerTap(); expect("Right click", fold) }

            // Put the pointer over the window, then hold and drag it.
            for _ in 0..<12 {
                let s = state(), dx = s.window.x + 100 - s.pointer.x, dy = s.window.y + 60 - s.pointer.y
                if abs(dx) < 50, abs(dy) < 40 { break }
                let f = pad.frame
                let ox = max(-0.3, min(0.3, dx / 1.6 / f.width)), oy = max(-0.3, min(0.3, dy / 1.6 / f.height))
                at(0.5, 0.45).press(forDuration: 0, thenDragTo: at(0.5 + ox, 0.45 + oy), withVelocity: .slow, thenHoldForDuration: 0)
            }
            let before = state()
            at(0.5, 0.4).press(forDuration: 0.6, thenDragTo: at(0.6, 0.5), withVelocity: .slow, thenHoldForDuration: 0.1)
            let after = state()
            XCTAssertEqual(after.hint, "Drop", "\(fold)")
            XCTAssertGreaterThan(after.window.x, before.window.x, "\(fold): hold then move drags the window")
            XCTAssertEqual(after.window.x - before.window.x, after.pointer.x - before.pointer.x, accuracy: 2)
        }
    }

    func testListAtEveryFold() throws {
        try set(.closed)
        app.launch()
        for fold in Fold.allCases {
            if fold != .closed { try set(fold) }
            Thread.sleep(forTimeInterval: 1.5)
            keep("list-\(fold)")
            let practice = app.buttons["Practice the trackpad"]
            XCTAssert(practice.exists, "\(fold)")
        }
    }
}
