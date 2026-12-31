import XCTest

/// A whole session against `BubbleHost --demo`, which session-test.sh starts.
@MainActor
final class SessionUITests: XCTestCase {
    let app = XCUIApplication()

    private func keep(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private struct Status { var live = false; var size = CGSize.zero; var frames = 0; var pointer = CGPoint.zero; var sound = 0, microphone = 0 }
    private func status() -> Status {
        let pad = app.otherElements["Trackpad"]
        guard pad.exists, let v = pad.value as? String else { return Status() }
        let n = v.split(whereSeparator: { " ,x".contains($0) }).compactMap { Double($0) }
        guard n.count == 7 else { return Status() }
        return Status(live: v.hasPrefix("live"), size: CGSize(width: n[0], height: n[1]), frames: Int(n[2]), pointer: CGPoint(x: n[3], y: n[4]), sound: Int(n[5]), microphone: Int(n[6]))
    }

    @discardableResult
    private func wait(_ what: String, _ seconds: Double = 20, _ ok: (Status) -> Bool) -> Status {
        let end = Date() + seconds
        var s = status()
        while !ok(s), Date() < end { Thread.sleep(forTimeInterval: 0.25); s = status() }
        XCTAssertTrue(ok(s), "\(what): \(s)")
        return s
    }

    func testWholeSession() throws {
        let invite = try XCTUnwrap(ProcessInfo.processInfo.environment["BUBBLE_INVITE"], "run through session-test.sh")
        let hinge = try XCTUnwrap(XCUIDevice.shared.hinge)
        hinge.angle = 0
        Thread.sleep(forTimeInterval: 2)
        app.launchArguments = ["-pair", invite, "-noclipboard"]
        app.launch()

        let first = wait("goes live", 40) { $0.live && $0.frames > 5 }
        Thread.sleep(forTimeInterval: 1)
        let t = Date(), a = status().frames
        Thread.sleep(forTimeInterval: 4)
        let rate = Double(status().frames - a) / Date().timeIntervalSince(t)
        print("FOLD session: \(Int(rate)) frames a second")
        XCTAssertGreaterThan(rate, 20)
        keep("session-closed")
        assertPictureMoves("closed")

        let pad = app.otherElements["Trackpad"]
        let from = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.4))
        let before = status().pointer
        from.press(forDuration: 0.01, thenDragTo: from.withOffset(CGVector(dx: 90, dy: 60)))
        wait("pointer follows the finger") { $0.pointer.x > before.x + 30 && $0.pointer.y > before.y + 20 }
        print("FOLD drag done", ProcessInfo.processInfo.systemUptime)
        from.tap()
        print("FOLD tap done", ProcessInfo.processInfo.systemUptime)

        app.buttons["Controls"].tap()
        app.buttons["Keyboard"].tap()
        XCTAssertTrue(app.buttons["Command"].waitForExistence(timeout: 8))
        keep("session-keyboard")
        app.buttons["Escape"].tap()
        app.buttons["Command"].tap()
        app.buttons["Left"].tap()
        app.buttons["Hide keyboard"].tap()

        hinge.angle = .pi
        let open = wait("matches the unfolded screen") { $0.live && $0.size.width > 0 && $0.size != first.size }
        wait("frames continue after unfolding") { $0.frames > open.frames + 20 }
        assertPictureMoves("open")
        keep("session-open")

        app.buttons["Controls"].tap()
        app.buttons["Close"].tap()
        let mac = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Demo Mac'")).firstMatch
        XCTAssertTrue(mac.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Demo Mac'")).count, 1, "the same computer is listed twice")
        Thread.sleep(forTimeInterval: 1.5)
        keep("session-list")
        mac.tap()
        wait("reconnects without a code") { $0.live && $0.frames > 5 }
        assertPictureMoves("reconnected")
        hinge.angle = 0
    }

    /// Pairs as a person does, from the sheet, with the phone open.
    func testPairingFromTheSheet() throws {
        let invite = try XCTUnwrap(ProcessInfo.processInfo.environment["BUBBLE_INVITE"], "run through session-test.sh")
        try XCTUnwrap(XCUIDevice.shared.hinge).angle = .pi
        Thread.sleep(forTimeInterval: 2)
        UIPasteboard.general.string = invite
        app.launch()
        let add = app.buttons["Add a computer"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 20))
        keep("list-empty")
        add.tap()
        let paste = app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        keep("session-sheet")
        paste.tap()
        // Only added; connecting is a tap, now and always.
        let mac = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Demo Mac'")).firstMatch
        XCTAssertTrue(mac.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 2)
        keep("list-added")
        XCTAssertFalse(app.otherElements["Trackpad"].exists)
        mac.press(forDuration: 1.2)
        app.buttons["Rename"].firstMatch.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(" two")
        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Demo Mac two'")).firstMatch.waitForExistence(timeout: 5))
        mac.press(forDuration: 1.2)
        app.buttons["Settings"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        keep("list-computer")
        app.buttons["Cancel"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        mac.tap()
        Thread.sleep(forTimeInterval: 5)
        assertPictureMoves("after pairing")

        // From now on, a tap is enough, even after the app was closed.
        app.terminate()
        app.launch()
        XCTAssertTrue(mac.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 2)
        mac.tap()
        Thread.sleep(forTimeInterval: 5)
        XCTAssertFalse(paste.exists, "asked for the code again")
        assertPictureMoves("second time")
        keep("second-time")
    }

    /// The button slides in once the picture is up; a tap before that goes to the desktop.
    private func openControls() {
        for _ in 0..<3 {
            _ = app.buttons["Controls"].waitForExistence(timeout: 8)
            Thread.sleep(forTimeInterval: 1.2)
            if app.buttons["Controls"].exists { app.buttons["Controls"].tap() }
            if app.buttons["Close"].firstMatch.waitForExistence(timeout: 3) { return }
        }
    }

    /// The pictures in the README: BUBBLE_INVITE is a Mac, BUBBLE_DESKTOP a computer worth looking at.
    func testPictures() throws {
        let e = ProcessInfo.processInfo.environment
        guard let first = e["BUBBLE_INVITE"], let desktop = e["BUBBLE_DESKTOP"] else { throw XCTSkip("only for taking pictures") }
        let hinge = try XCTUnwrap(XCUIDevice.shared.hinge)
        hinge.angle = 0
        for link in [first, desktop] {
            app.launchArguments = ["-pair", link, "-noclipboard"]
            app.launch()
            wait("goes live", 40) { $0.live && $0.frames > 0 }
            Thread.sleep(forTimeInterval: 1)
            openControls()
            app.buttons["Close"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 2)
            if link == first { app.terminate() }
        }
        let tiles = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Ready'"))
        for _ in 0..<40 where tiles.count < 2 { Thread.sleep(forTimeInterval: 0.25) }
        XCTAssertEqual(tiles.count, 2)
        keep("list-closed")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Workshop'")).firstMatch.tap()
        wait("opens again", 20) { $0.live && $0.frames > 0 }
        Thread.sleep(forTimeInterval: 3)
        keep("session-closed")
        openControls()
        Thread.sleep(forTimeInterval: 1)
        keep("session-tools")
        app.buttons["Keyboard"].tap()
        XCTAssertTrue(app.buttons["Super"].firstMatch.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 2)
        keep("session-keyboard")
        app.buttons["Hide keyboard"].tap()
        let before = status().size
        hinge.angle = .pi
        wait("matches the unfolded screen") { $0.live && $0.size.width > 0 && $0.size != before }
        Thread.sleep(forTimeInterval: 4)
        keep("session-open")
        openControls()
        app.buttons["Close"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 2.5)
        keep("list-open")
        hinge.angle = 0
    }

    /// Nothing but the way in and out, for looking at.
    func testOpenAndClose() throws {
        let invite = try XCTUnwrap(ProcessInfo.processInfo.environment["BUBBLE_INVITE"])
        try XCTUnwrap(XCUIDevice.shared.hinge).angle = ProcessInfo.processInfo.environment["BUBBLE_OPEN"] == nil ? 0 : .pi
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-pair", invite, "-noclipboard"]
        app.launch()
        for _ in 0..<2 {
            wait("goes live", 40) { $0.live && $0.frames > 5 }
            XCTAssertTrue(app.buttons["Controls"].waitForExistence(timeout: 8))
            app.buttons["Controls"].tap()
            app.buttons["Close"].firstMatch.tap()
            let tile = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Ready'")).firstMatch
            XCTAssertTrue(tile.waitForExistence(timeout: 8))
            XCTAssertFalse(app.staticTexts["Waking it up"].exists, "nothing says it is connecting once it is closed")
            Thread.sleep(forTimeInterval: 1.5)
            tile.tap()
        }
    }

    /// Super held by one finger; super-test.sh checks what the desktop made of it.
    func testSuper() throws {
        let invite = try XCTUnwrap(ProcessInfo.processInfo.environment["BUBBLE_INVITE"])
        try XCTUnwrap(XCUIDevice.shared.hinge).angle = 0
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-pair", invite, "-noclipboard"]
        app.launch()
        wait("goes live", 40) { $0.live && $0.frames > 0 }
        let key = app.descendants(matching: .any)["Super key"].firstMatch
        XCTAssertTrue(key.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 2)
        let k = CGPoint(x: key.frame.midX, y: key.frame.midY)
        let pad = app.otherElements["Trackpad"], size = app.frame.size
        // The pointer goes to the middle, where the window is.
        for _ in 0..<14 {
            let s = status(), dx = s.size.width / 2 - s.pointer.x, dy = s.size.height / 2 - s.pointer.y
            if abs(dx) < 40, abs(dy) < 40 { break }
            pad.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).press(forDuration: 0, thenDragTo:
                pad.coordinate(withNormalizedOffset: CGVector(dx: 0.5 + max(-0.35, min(0.35, dx / 2 / size.width)), dy: 0.45 + max(-0.35, min(0.35, dy / 2 / size.height)))), withVelocity: .slow, thenHoldForDuration: 0)
        }
        NSLog("SUPER held alone"); key.press(forDuration: 1.5); Thread.sleep(forTimeInterval: 1) // opens the overview
        key.press(forDuration: 0.1); Thread.sleep(forTimeInterval: 1) // and closes it
        let p = CGPoint(x: size.width * 0.45, y: size.height * 0.35)
        try Fingers.play([[(k, 0), (k, 5)], [(p, 1.5), (CGPoint(x: p.x + 40, y: p.y + 60), 3), (CGPoint(x: p.x + 40, y: p.y + 60), 3.5)]])
        Thread.sleep(forTimeInterval: 0.8)
        // Two fingers resize, but the simulator can't hold three at once; see TrackpadTests.
        app.buttons["Controls"].tap(); app.buttons["Keyboard"].firstMatch.tap()
        let letter = app.keys["q"].firstMatch
        XCTAssertTrue(letter.waitForExistence(timeout: 6))
        Thread.sleep(forTimeInterval: 1)
        keep("session-keyboard")
        XCTAssertLessThan(key.frame.maxY, app.keyboards.firstMatch.frame.minY, "Super is above the keyboard")
        let up = CGPoint(x: key.frame.midX, y: key.frame.midY), l = CGPoint(x: letter.frame.midX, y: letter.frame.midY)
        try Fingers.play([[(up, 0), (up, 3)], [(l, 1.2), (l, 1.3)]])
        Thread.sleep(forTimeInterval: 1)
    }

    /// The keys on the screen, and everything besides the picture, as with a Linux computer.
    func testKeysSoundAndCamera() throws {
        let invite = try XCTUnwrap(ProcessInfo.processInfo.environment["BUBBLE_INVITE"]).replacingOccurrences(of: "s=mac", with: "s=linux")
        try XCTUnwrap(XCUIDevice.shared.hinge).angle = ProcessInfo.processInfo.environment["BUBBLE_OPEN"] == nil ? 0 : .pi
        XCUIDevice.shared.orientation = ProcessInfo.processInfo.environment["BUBBLE_SIDEWAYS"] == nil ? .portrait : .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        app.launchArguments = ["-pair", invite, "-noclipboard"]
        app.launch()
        wait("goes live", 40) { $0.live && $0.frames > 0 }
        wait("sound arrives") { $0.sound > 50 }
        let key = app.descendants(matching: .any)["Super key"].firstMatch
        XCTAssertTrue(key.waitForExistence(timeout: 5), "Super is there from the start")
        XCTAssertLessThan(key.frame.midX, app.frame.width * 0.25); XCTAssertGreaterThan(key.frame.midY, app.frame.height * 0.85)
        keep("session-key")

        // Held by one finger while another moves the pointer.
        let k = CGPoint(x: key.frame.midX, y: key.frame.midY), p = CGPoint(x: app.frame.width * 0.5, y: app.frame.height * 0.4)
        let before = status().pointer
        try Fingers.play([[(k, 0), (k, 2)], [(p, 0.5), (p, 0.55), (CGPoint(x: p.x + 60, y: p.y + 40), 1.2), (CGPoint(x: p.x + 60, y: p.y + 40), 1.4)]])
        // Fingers gives places in the upright screen's terms.
        if ProcessInfo.processInfo.environment["BUBBLE_SIDEWAYS"] == nil { wait("pointer moved while the key was held") { $0.pointer.x > before.x + 20 && $0.pointer.y > before.y + 10 } }

        XCTAssertTrue(app.staticTexts["Gamepad connected"].waitForNonExistence(timeout: 6))
        Thread.sleep(forTimeInterval: 0.6)
        app.buttons["Controls"].tap()
        XCTAssertTrue(app.buttons["Microphone"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        keep("session-panel")
        app.buttons["Microphone"].tap()
        app.buttons["Camera"].tap()
        wait("microphone is picked up") { $0.microphone > 20 }
        Thread.sleep(forTimeInterval: 1)
        keep("session-panel-on")
        app.buttons["Keys"].tap()
        XCTAssertTrue(app.buttons["Add Escape"].waitForExistence(timeout: 5))
        app.buttons["Add Escape"].tap(); app.buttons["Add Right click"].tap()
        Thread.sleep(forTimeInterval: 1)
        keep("session-keys-edit")
        let remove = app.buttons["Remove Escape"].firstMatch.exists
        XCTAssertTrue(remove)
        app.buttons["Done"].tap()
        let esc = app.descendants(matching: .any)["Escape key"].firstMatch
        XCTAssertTrue(esc.waitForExistence(timeout: 5))
        esc.tap()
        app.descendants(matching: .any)["Right click key"].firstMatch.press(forDuration: 0.5)
        Thread.sleep(forTimeInterval: 0.6)
        keep("session-drops")
        XCTAssertTrue(app.buttons["Turn off the microphone"].exists)
        app.buttons["Controls"].tap()
        app.buttons.matching(identifier: "Settings").allElementsBoundByIndex.last { $0.isHittable }?.tap()
        Thread.sleep(forTimeInterval: 1.2)
        keep("session-settings")
        app.buttons["Done"].firstMatch.tap()
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Pick a computer"].waitForExistence(timeout: 8) || app.buttons["Practice the trackpad"].waitForExistence(timeout: 4))
        Thread.sleep(forTimeInterval: 1.2)
        keep("session-list-after")
        // The keys are still there next time.
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Ready'")).firstMatch.tap()
        XCTAssertTrue(esc.waitForExistence(timeout: 12))
    }

    /// Counting frames isn't enough: what is on screen has to change.
    private func assertPictureMoves(_ what: String) {
        var seen = Set<Data>()
        for _ in 0..<4 { seen.insert(app.screenshot().pngRepresentation); Thread.sleep(forTimeInterval: 0.4) }
        XCTAssertEqual(seen.count, 4, "picture frozen: \(what)")
    }
}

/// Several fingers at once, each with its own path of places and times.
/// XCTest can do this, but has no public way to ask for it.
@MainActor enum Fingers {
    static func play(_ paths: [[(at: CGPoint, time: Double)]]) throws {
        typealias New = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Unmanaged<AnyObject>
        typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
        typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
        func call<F>(_ o: NSObject, _ name: String, _: F.Type) throws -> (F, Selector) {
            let s = NSSelectorFromString(name)
            return (unsafeBitCast(try XCTUnwrap(o.method(for: s), name), to: F.self), s)
        }
        let path = try XCTUnwrap(NSClassFromString("XCPointerEventPath") as? NSObject.Type), event = try XCTUnwrap(NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type)
        let record = try XCTUnwrap((event.perform(NSSelectorFromString("alloc")).takeUnretainedValue() as? NSObject)?
            .perform(NSSelectorFromString("initWithName:"), with: "fingers").takeUnretainedValue() as? NSObject)
        for p in paths {
            let blank = path.perform(NSSelectorFromString("alloc")).takeUnretainedValue() as! NSObject
            let (new, s) = try call(blank, "initForTouchAtPoint:offset:", New.self)
            let finger = new(blank, s, p[0].at, p[0].time).takeUnretainedValue() as! NSObject
            let (move, m) = try call(finger, "moveToPoint:atOffset:", Move.self), (lift, l) = try call(finger, "liftUpAtOffset:", Lift.self)
            // In small steps, as a finger moves.
            // Too many, or ones that go nowhere, and the whole gesture is hurried.
            for (a, b) in zip(p, p.dropFirst()) where a.at != b.at {
                let n = max(1, Int((b.time - a.time) * 20))
                for i in 1...n { let f = Double(i) / Double(n); move(finger, m, CGPoint(x: a.at.x + (b.at.x - a.at.x) * f, y: a.at.y + (b.at.y - a.at.y) * f), a.time + (b.time - a.time) * f) }
            }
            lift(finger, l, p.last!.time)
            _ = record.perform(NSSelectorFromString("addPointerEventPath:"), with: finger)
        }
        let device = XCUIDevice.shared as NSObject
        let synthesizer = try XCTUnwrap(device.perform(NSSelectorFromString("eventSynthesizer")).takeUnretainedValue() as? NSObject)
        let done = XCTestExpectation(description: "touches"), block: @convention(block) (Bool, AnyObject?) -> Void = { _, _ in done.fulfill() }
        _ = synthesizer.perform(NSSelectorFromString("synthesizeEvent:completion:"), with: record, with: block)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 25), .completed)
    }
}
