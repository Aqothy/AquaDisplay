import XCTest

/// Real touches on a real list: what UIKit does with a finger, a selection, and VoiceOver can't be
/// simulated by the package tests.
@MainActor final class TouchTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() { continueAfterFailure = false }

    private func launch(_ mode: String) {
        app.launchArguments = [mode]
        app.launch()
        wait(for: "ready=true")
    }

    private func state(_ key: String) -> String {
        let fields = app.staticTexts["state"].label.split(separator: ";")
        return fields.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } ?? ""
    }

    private func wait(for text: String, timeout: TimeInterval = 15, line: UInt = #line) {
        let label = app.staticTexts["state"]
        let shows = expectation(for: NSPredicate(format: "label CONTAINS %@", text), evaluatedWith: label)
        let result = XCTWaiter.wait(for: [shows], timeout: timeout)
        XCTAssertEqual(result, .completed, "no \(text) in \(label.label)", line: line)
    }

    private func point(_ x: Double, _ y: Double) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    /// Rows vanish under a finger that rests on the list, then under one that drags it.
    func testListShrinksUnderAFinger() {
        launch("rest")
        point(0.5, 0.5).press(forDuration: 0.4)
        wait(for: "shrunk=true")
        wait(for: "moving=false")
        XCTAssertEqual(state("past-end"), "0")
        launch("drag")
        point(0.5, 0.6).press(
            forDuration: 0.1, thenDragTo: point(0.5, 0.3), withVelocity: .slow, thenHoldForDuration: 0.3)
        wait(for: "shrunk=true")
        wait(for: "moving=false")
        XCTAssertEqual(state("past-end"), "0")
    }

    func testStreamedReplyStaysInPlace() {
        launch("stream")
        wait(for: "streamed=300", timeout: 30)
        XCTAssertEqual(state("overlaps"), "0")
        XCTAssertEqual(state("following"), "true")
        XCTAssertEqual(state("past-end"), "0")
    }

    /// VoiceOver and other assistive apps see each row, not the list as one element. A long press selects
    /// the word under the finger, and the menu's Copy copies it.
    func testLongPressSelectsAndCopies() {
        launch("")
        let rows = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Row '"))
        XCTAssertGreaterThan(rows.count, 5)
        point(0.3, 0.3).press(forDuration: 1)
        let word = NSPredicate(format: "label MATCHES %@", ".*selected=(lorem|ipsum|Row|\\d+);.*")
        let selects = expectation(for: word, evaluatedWith: app.staticTexts["state"])
        XCTAssertEqual(XCTWaiter.wait(for: [selects], timeout: 5), .completed, state("selected"))
        let copy = app.menuItems["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.tap()
        XCTAssertFalse(state("selected").isEmpty)
    }

    func testFlingsDropNoFrames() {
        launch("scroll")
        for _ in 0..<8 { app.swipeUp(velocity: .fast) }
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        wait(for: "moving=false")
        let late = Int(state("late")) ?? .max
        print("late frames: \(late)")
        XCTAssertLessThan(late, 6)
    }

    /// Turns VoiceOver on through Siri. It must read the rows in order, also those below the screen.
    func testVoiceOverReadsRowsInOrder() {
        launch("voiceover")
        let siri = XCUIDevice.shared.siriService
        siri.activate(voiceRecognitionText: "Turn on VoiceOver")
        addTeardownBlock { @MainActor in
            siri.activate(voiceRecognitionText: "Turn off VoiceOver")
            self.wait(for: "voiceover=false", timeout: 20)
        }
        wait(for: "voiceover=true", timeout: 20)
        app.activate()
        for _ in 0..<12 { app.swipeRight(velocity: .fast) }
        let rows = state("focused").split(separator: ",").map(String.init)
        let first = rows.first == "Row 0" ? 0 : 1
        XCTAssertGreaterThan(rows.count, 8)
        XCTAssertEqual(rows, (first..<(first + rows.count)).map { "Row \($0)" })
    }
}
