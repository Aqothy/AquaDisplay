import XCTest

/// Real touches on a real list: what UIKit does with a finger, a selection, and VoiceOver can't be
/// simulated by the package tests.
@MainActor final class TouchTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() { continueAfterFailure = false }

    private static var usesVoiceOver = false

    /// No other test works with VoiceOver, so its tests come last, and it goes off after them, also if an earlier run left
    /// it on. If it went off between them, it could stay silent when it comes on again seconds later.
    override class func tearDown() {
        #if !targetEnvironment(simulator)
            MainActor.assumeIsolated {
                guard usesVoiceOver else { return }
                XCUIDevice.shared.siriService.activate(voiceRecognitionText: "Turn off VoiceOver")
                XCTAssert(TouchTests().waits(20) { $0.contains("voiceover=false") }, "VoiceOver is still on")
            }
        #endif
        super.tearDown()
    }

    /// Shows a new list. Launching the app takes longer than most tests, so they share one.
    private func show(_ mode: String) {
        if app.state != .runningForeground { app.launch() }
        app.buttons[mode].tap()
        wait(for: "ready=\(mode)")
    }

    private func state(_ key: String) -> String {
        let fields = app.staticTexts["state"].label.split(separator: ";")
        return fields.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } ?? ""
    }

    private func wait(for text: String, timeout: TimeInterval = 15, line: UInt = #line) {
        XCTAssert(waits(timeout) { $0.contains(text) }, "no \(text) in \(app.staticTexts["state"].label)", line: line)
    }

    /// XCTest's own expectations look only once a second.
    private func waits(_ timeout: TimeInterval, until isShown: (String) -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !isShown(app.staticTexts["state"].label) {
            if Date() > deadline { return false }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return true
    }

    private func point(_ x: Double, _ y: Double) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    /// Rows vanish under a finger that rests on the list, then under one that drags it.
    func testListShrinksUnderAFinger() {
        show("rest")
        point(0.5, 0.5).press(forDuration: 0.4)
        wait(for: "shrunk=true")
        wait(for: "moving=false")
        XCTAssertEqual(state("past-end"), "0")
        show("drag")
        point(0.5, 0.6).press(
            forDuration: 0.1, thenDragTo: point(0.5, 0.3), withVelocity: .slow, thenHoldForDuration: 0.3)
        wait(for: "shrunk=true")
        wait(for: "moving=false")
        XCTAssertEqual(state("past-end"), "0")
    }

    /// Turns the screen, which goes on after XCTest returns.
    private func turn(to orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let hasTurned = waits(5) {
            let size = app.windows.firstMatch.frame.size
            return orientation.isLandscape == (size.width > size.height) && $0.contains("width=\(Int(size.width));")
        }
        XCTAssert(hasTurned)
    }

    /// The screen turns during the reply, and back while the reader is in the middle of it. A finger that slowly goes on past
    /// the end takes the text along, also while lines arrive.
    func testStreamedReplyStaysInPlace() {
        show("stream")
        turn(to: .landscapeLeft)
        wait(for: "streamed=300", timeout: 30)
        XCTAssertEqual(state("following"), "true")
        XCTAssertEqual(state("past-end"), "0")
        point(0.5, 0.9).press(forDuration: 0, thenDragTo: point(0.5, 0.65), withVelocity: 100, thenHoldForDuration: 0)
        XCTAssertEqual(state("pulls"), "0")
        XCTAssertEqual(state("following"), "true")
        wait(for: "moving=false")
        point(0.5, 0.3).press(forDuration: 0.1, thenDragTo: point(0.5, 0.6), withVelocity: .slow, thenHoldForDuration: 0.1)
        wait(for: "moving=false")
        let top = state("top")
        XCTAssertFalse(top.isEmpty)
        turn(to: .portrait)
        XCTAssertEqual(state("top"), top)
        XCTAssertEqual(state("overlaps"), "0")
    }

    /// VoiceOver and other assistive apps see each row, not the list as one element. A long press selects
    /// the word under the finger, and the menu's Copy copies it.
    func testLongPressSelectsAndCopies() {
        show("plain")
        let rows = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Row '"))
        XCTAssertGreaterThan(rows.count, 5)
        // On its first line. Between rows, the last word and the space after it are selected, as in Apple's text view.
        rows.element(boundBy: 3).coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 80, dy: 16)).press(forDuration: 1)
        let selects = waits(5) { $0.range(of: "selected=(lorem|ipsum|Row|\\d+);", options: .regularExpression) != nil }
        XCTAssert(selects, state("selected"))
        let copy = app.menuItems["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        // The system's own actions are there too, as in Apple's text view.
        XCTAssert(app.menuItems["Look Up"].firstMatch.exists)
        copy.tap()
        let word = state("selected")
        XCTAssertFalse(word.isEmpty)
        // A tap on it shows the menu again and keeps it.
        let handles = state("handles").split(separator: ",").compactMap { Double($0) }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: (handles[0] + handles[2]) / 2, dy: handles[1])).tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(state("selected"), word)
        XCTAssertEqual(state("taps"), "0")
        point(0.5, 0.8).tap()
        XCTAssert(waits(5) { $0.contains("selected=;") })
    }

    /// The next touch after a tap scrolls. Apple's text view would select words with it, or ignore it.
    func testScrollsRightAfterATap() {
        show("plain")
        for taps in 1...3 {
            let top = state("top")
            point(0.5, 0.6).tap()
            point(0.5, 0.6).press(forDuration: 0, thenDragTo: point(0.5, 0.3), withVelocity: .fast, thenHoldForDuration: 0)
            wait(for: "moving=false")
            XCTAssertNotEqual(state("top"), top)
            XCTAssertEqual(state("selected"), "")
            XCTAssertEqual(state("taps"), "\(taps)")
        }
        // Of two taps the second only selects a word.
        point(0.5, 0.6).doubleTap()
        XCTAssert(waits(5) { !$0.contains("selected=;") })
        XCTAssertEqual(state("taps"), "4")
    }

    /// A link opens at the first tap, without waiting for a second one, which opens nothing. Nor does a short scroll.
    func testOpensALinkAtOnce() {
        show("links")
        let place = state("link").split(separator: ",").compactMap { Double($0) }
        let link = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: place[0], dy: place[1]))
        let below = link.withOffset(CGVector(dx: 0, dy: 30))
        for (start, end) in [(below, link), (link, below)] {
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
            wait(for: "moving=false")
        }
        XCTAssertEqual(state("opened"), "0")
        link.doubleTap()
        // UIKit selects the word that was tapped twice.
        XCTAssert(waits(5) { !$0.contains("selected=;") })
        XCTAssertEqual(state("opened"), "1")
        // Its menu goes with it.
        point(0.5, 0.8).tap()
        XCTAssert(waits(5) { $0.contains("selected=;") })
    }

    /// A long press on a link, or on a table that the app gives a menu, shows that and selects nothing. Other text is
    /// selected as ever, and the text of the table by two taps.
    func testLongPressShowsTheMenuOfWhatIsUnderIt() {
        show("menu")
        let link = state("link").split(separator: ",").compactMap { Double($0) }
        for (place, marked) in [
            (app.staticTexts["Table 0"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)), "t0"),
            (app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: link[0], dy: link[1])), "r3 link"),
        ] {
            place.press(forDuration: 0.6)
            let mark = app.buttons["Mark"].firstMatch
            XCTAssert(waits(5) { _ in mark.exists }, marked)
            XCTAssertEqual(state("selected"), "")
            XCTAssertEqual(app.buttons["Copy Link"].exists, marked == "r3 link")
            mark.tap()
            XCTAssert(waits(5) { $0.contains("marked=\(marked);") }, state("marked"))
        }
        let table = app.staticTexts["Table 0"].firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 30, dy: 22))
        table.doubleTap()
        XCTAssert(waits(5) { $0.contains("selected=Table;") }, state("selected"))
        // Two taps on what can't be selected select nothing, also not in the row beside it.
        let bubble = app.staticTexts["Bubble 1"].firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 30, dy: 22))
        bubble.doubleTap()
        XCTAssert(waits(5) { $0.contains("selected=;") }, state("selected"))
        // Not the next row: iOS leaves a selection alone for a press right below it.
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Row 102'")).firstMatch
            .coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 80, dy: 16)).press(forDuration: 0.6)
        XCTAssert(waits(5) { $0.range(of: "selected=(lorem|ipsum|Row|102);", options: .regularExpression) != nil }, state("selected"))
    }

    /// As in Apple's text view: held at the bottom or top, a handle selects on past the screen, from the other handle.
    func testHandleAtTheEdgeScrolls() {
        for goesDown in [true, false] {
            show("plain")
            app.swipeUp(velocity: .fast)
            wait(for: "moving=false")
            point(0.5, 0.5).press(forDuration: 1)
            XCTAssert(waits(5) { !$0.contains("handles=;") })
            let handles = state("handles").split(separator: ",").compactMap { Double($0) }
            XCTAssertEqual(handles.count, 4)
            let word = state("selected")
            let (x, y) = goesDown ? (handles[2], handles[3] + 12) : (handles[0], handles[1] - 12)
            let height = app.windows.firstMatch.frame.height
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).press(
                forDuration: 0.1, thenDragTo: point(0.4, (goesDown ? height - 12 : 12) / height), withVelocity: .slow,
                thenHoldForDuration: 1.5)
            // The rest of a screen from its middle has about 600 characters.
            XCTAssert(waits(5) { _ in state("selected").count > 1_200 }, state("selected"))
            let selected = state("selected")
            XCTAssert(goesDown ? selected.hasPrefix(word) : selected.hasSuffix(word))
            XCTAssert(app.menuItems["Copy"].firstMatch.waitForExistence(timeout: 5))
        }
    }

    /// The scroll bar goes to the end past rows of any length, which are far taller or shorter than they guessed. None is
    /// ever empty.
    func testScrollBarShowsNoEmptyRows() {
        show("bar")
        let screen = app.windows.firstMatch.frame.size
        // The bar shows once the list scrolls.
        point(0.5, 0.6).press(forDuration: 0, thenDragTo: point(0.5, 0.57), withVelocity: .slow, thenHoldForDuration: 0.1)
        point(1 - 4 / screen.width, 118 / screen.height).press(
            forDuration: 0.3, thenDragTo: point(1 - 4 / screen.width, 1), withVelocity: 800, thenHoldForDuration: 0.3)
        wait(for: "moving=false")
        XCTAssertEqual(state("blank"), "0")
        XCTAssertEqual(state("following"), "true")
    }

    /// The same random touches select, scroll, and show the menu as in Apple's own text view. SEED repeats a run.
    func testTouchesDoWhatAppleDoes() {
        let seed = ProcessInfo.processInfo.environment["SEED"].flatMap(UInt64.init) ?? .random(in: 0..<1_000_000)
        var (random, touches) = (seed, [Touch]())
        open("text")
        let ours = (0..<10).map { _ in
            let touch = randomTouch(&random)
            touches.append(touch)
            return look(after: touch)
        }
        open("apple")
        for (touch, ours) in zip(touches, ours) {
            let apples = look(after: touch)
            XCTAssertEqual(ours.shown, apples.shown, "SEED=\(seed) \(touch)")
            XCTAssertEqual(ours.top, apples.top, accuracy: 7, "SEED=\(seed) \(touch)")
            // A drag can begin to scroll a frame later. From there on the same touches are on other words.
            if ours.top != apples.top { break }
        }
    }

    private struct Touch {
        var taps = 0
        var duration: TimeInterval = 0
        let start: CGPoint
        var end: CGPoint?
    }

    private func open(_ mode: String) {
        app.launchArguments = ["-mode", mode]
        app.launch()
        wait(for: "ready=true")
    }

    private func numbers(_ key: String) -> [Double] { state(key).split(separator: ",").compactMap { Double($0) } }

    private func randomTouch(_ random: inout UInt64) -> Touch {
        let copy = app.menuItems["Copy"]
        let menu = copy.exists ? copy.frame.insetBy(dx: 0, dy: -30) : .null
        func isFree(_ point: CGPoint) -> Bool {
            (200...700).contains(point.y) && (menu.isNull || !(menu.minY...menu.maxY).contains(point.y))
        }
        func points(_ key: String) -> [CGPoint] {
            let numbers = numbers(key)
            return stride(from: 0, to: numbers.count, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) }
        }
        func pick(_ count: Int) -> Int {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(random >> 33) % count
        }
        let places = points("places").filter(isFree)
        let (start, end) = (places[pick(places.count)], places[pick(places.count)])
        let handles = points("handles")
        switch pick(8) {
        case 0: return Touch(taps: 1, start: start)
        case 1: return Touch(taps: 2, start: start)
        case 2: return Touch(duration: 0.8, start: start)
        case 3: return Touch(duration: 0.8, start: start, end: end)
        case 4...6 where !handles.isEmpty:
            // UIKit does it a few points apart in its own view once a handle passes the other one, and hides the menu there if
            // the handle stays where it was.
            let isLast = pick(2) == 1
            var handle = handles[isLast ? 1 : 0]
            let ends = places.filter { abs($0.y - handle.y) > 80 && (isLast ? $0.y > handles[0].y : $0.y < handles[1].y) }
            handle.y += isLast ? 14 : -14
            if isFree(handle), !ends.isEmpty { return Touch(duration: 0.1, start: handle, end: ends[pick(ends.count)]) }
        default: break
        }
        return Touch(start: start, end: end)
    }

    private func look(after touch: Touch) -> (shown: String, top: Double) {
        func at(_ point: CGPoint) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
        }
        if let end = touch.end {
            at(touch.start).press(forDuration: touch.duration, thenDragTo: at(end), withVelocity: .slow, thenHoldForDuration: 0.2)
        } else if touch.taps == 0 {
            at(touch.start).press(forDuration: touch.duration)
        } else {
            touch.taps == 1 ? at(touch.start).tap() : at(touch.start).doubleTap()
        }
        wait(for: "ready=true")
        return ("selected \(state("selected")), menu \(app.menuItems["Copy"].exists)", numbers("top")[0])
    }

    func testFlingsDropNoFrames() {
        show("scroll")
        for _ in 0..<8 { app.swipeUp(velocity: .fast) }
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        wait(for: "moving=false")
        let late = Int(state("late")) ?? .max
        print("late frames: \(late)")
        XCTAssertLessThan(late, 6)
    }

    /// Reads through photos that were never decoded before, then flings past more of them.
    func testPhotosAreThereBeforeTheyAreSeen() {
        show("photos")
        wait(for: "photos-shown=true")
        let opening = Int(state("blank")) ?? .max
        for _ in 0..<8 { app.swipeUp(velocity: .default) }
        wait(for: "moving=false")
        let reading = (Int(state("blank")) ?? .max) - opening
        for _ in 0..<8 { app.swipeUp(velocity: .fast) }
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        wait(for: "moving=false")
        let flinging = (Int(state("blank")) ?? .max) - opening - reading
        let late = Int(state("late")) ?? .max
        print("frames with a blank photo: \(opening) opening, \(reading) reading, \(flinging) flinging; late: \(late)")
        XCTAssertEqual(reading, 0)
        XCTAssertLessThan(late, 6)
    }

    /// Text and new photos at speeds and with turns that no finger makes, then the fastest that fingers can.
    func testStormKeepsUp() {
        show("storm")
        // Reading the screen meanwhile would cost the app frames.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 16))
        wait(for: "settled", timeout: 30)
        let report = state("storm").replacingOccurrences(of: "|", with: "\nstorm ")
        print("storm \(report)")
        XCTAssertEqual(report.components(separatedBy: "missing rows 0, overlaps 0").count, 6)
        for index in 0..<16 {
            // Every few swipes one turns the list around while it is still moving.
            if index % 4 == 3 { app.swipeDown(velocity: 10_000) } else { app.swipeUp(velocity: 10_000) }
        }
        wait(for: "moving=false")
        print("storm of fingers, late frames: \(state("late"))")
        XCTAssertLessThan(Int(state("late")) ?? .max, 6)
    }

    /// VoiceOver must read the rows and their buttons in order, also those below the screen, until the buttons of the
    /// first rows are used again for later ones.
    func testVoiceOverReadsRowsInOrder() {
        startVoiceOver(in: "voiceover")
        let buttons = [[], ["Copy", "Fork"], ["Copy"], ["Copy", "Fork"]]
        let all = (0..<80).flatMap { row in (["Row"] + buttons[row % 4]).map { "\($0) \(row)" } }
        goToRow(2)
        let next = (all.firstIndex(of: "Row 2") ?? 0) + 1
        XCTAssertEqual(moveVoiceOver(by: .rightArrow, [.control, .option], times: 24), Array(all[next...].prefix(24)))
    }

    /// As in Apple's text views, VoiceOver's command for the next link must find those in the text. It must also stay on
    /// one while rows arrive.
    func testVoiceOverGoesToLinks() {
        startVoiceOver(in: "links")
        goToRow(5)
        let link = XCUIKeyboardKey(rawValue: "l")
        XCTAssert(press(link, [.control, .option, .command]))
        // A row has arrived. VoiceOver takes most of a second to leave an element that it thinks is gone.
        let left = XCTDarwinNotificationExpectation(notificationName: "org.aquadisplay.focus")
        left.isInverted = true
        wait(for: [left], timeout: 2)
        _ = moveVoiceOver(by: link, [.control, .option, .command], times: 3)
        XCTAssertEqual(focused.suffix(5), ["Row 5", "Link 5", "Link 7", "Link 9", "Link 11"])
    }

    /// Row by row from the first. In the first seconds after an app opens, VoiceOver can start over and miss a key.
    private func goToRow(_ index: Int) {
        var missed = 0
        while focused.last != "Row \(index)", missed < 3 {
            if !press(.rightArrow, [.control, .option]) { missed += 1 }
        }
        XCTAssertEqual(focused.last, "Row \(index)")
    }

    /// What VoiceOver was on so far.
    private var focused: [String] { state("focused").split(separator: ",").map(String.init) }

    /// Presses the keys of a VoiceOver command `times` times, each once VoiceOver has done the last one, and returns
    /// what it went to. The app tells of each, as reading its screen meanwhile would ask it for the elements that
    /// VoiceOver is moving between. After a touch, XCTest would wait five seconds while VoiceOver is on.
    private func moveVoiceOver(by key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags, times: Int) -> [String] {
        for _ in 0..<times {
            guard press(key, flags) else {
                XCTFail("VoiceOver stopped after \(focused)")
                break
            }
        }
        return focused.suffix(times)
    }

    /// Whether VoiceOver moved.
    private func press(_ key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags) -> Bool {
        let moved = XCTDarwinNotificationExpectation(notificationName: "org.aquadisplay.focus")
        app.typeKey(key, modifierFlags: flags)
        return XCTWaiter().wait(for: [moved], timeout: 5) == .completed
    }

    private func startVoiceOver(in mode: String) {
        app.launchArguments = ["-mode", mode]
        app.launch()
        wait(for: "ready=\(mode)")
        Self.usesVoiceOver = true
        if state("voiceover") == "false" {
            XCUIDevice.shared.siriService.activate(voiceRecognitionText: "Turn on VoiceOver")
            wait(for: "voiceover=true", timeout: 20)
            // VoiceOver is on no row after Siri, in Apple's views too. In an app that opens it goes to the first.
            app.launch()
            wait(for: "ready=\(mode)")
        }
        // Shown the first time.
        let welcome = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts["VoiceOver Gestures"]
        if welcome.exists { welcome.buttons.firstMatch.doubleTap() }
    }
}
