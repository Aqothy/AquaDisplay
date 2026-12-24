import AppKit
import AquaDisplay
import SwiftUI

/// VoiceOver must read every row and its buttons in order with VO-Right, also those below the window, and must never be
/// on another button than the one it said. Needs "Allow VoiceOver to be controlled with AppleScript", in VoiceOver
/// Utility. Turns VoiceOver off again.
@MainActor final class VoiceOver {
    private let buttons = Buttons()
    private let window = NSWindow(
        contentRect: CGRect(x: 200, y: 200, width: 420, height: 240), styleMask: [.titled], backing: .buffered,
        defer: false)

    func run() async -> [String] {
        let rows = (0..<60).map { Message($0) }
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .bottomPinned))
        controller.setItems(rows)
        controller.scrollToItem("r0")
        window.title = "AquaDisplay check"
        window.contentView = NSHostingView(rootView: DisplayView(controller: controller, overlayProvider: buttons))
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        let wasOn = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver").isEmpty
        if !wasOn { await turn(on: true) }
        // It starts on a row, inside its text, or on something around the rows, and can't always tell at first.
        // So go into a row's text, and out again onto the row.
        for _ in 0..<20 where await !textUnderCursor().hasPrefix("Row") {
            // An app started from a terminal may not bring itself to the front.
            await tell("set frontmost of (first process whose unix id is \(getpid())) to true", app: "System Events")
            await pause(500)
            await move("into item")
        }
        await move("into item")
        await move("out of item")
        let failures = await readsInOrder(rows) + staysOnItsButton(controller)
        if !wasOn { await turn(on: false) }
        return failures
    }

    private func readsInOrder(_ rows: [Message]) async -> [String] {
        var (read, hidden): ([String], [String]) = ([], [])
        for _ in 0..<25 {
            let text = await textUnderCursor()
            read.append(text)
            if !text.hasPrefix("Row"), !isInWindow(await tell("return bounds of vo cursor")) { hidden.append(text) }
            await move("right")
        }
        let all = rows.flatMap(\.reading)
        let first = all.firstIndex(of: read[0]) ?? 0
        return (read == Array(all[first...].prefix(read.count)) ? [] : ["VoiceOver read \(read)"])
            + (hidden.isEmpty ? [] : ["VoiceOver was on buttons outside the window: \(hidden)"])
    }

    /// Rests on a button while the list goes to its end and follows replies that stream in there.
    private func staysOnItsButton(_ controller: DisplayController) async -> [String] {
        for _ in 0..<4 where await !textUnderCursor().hasPrefix("Copy") { await move("right") }
        guard await textUnderCursor().hasPrefix("Copy") else { return ["VoiceOver got to no button"] }
        controller.jumpToEnd(animated: false)
        var wrong: [String] = []
        for index in 60..<76 {
            for words in 1...30 {
                let row = Message(index, words: words * 3)
                controller.replaceItems(min(index, controller.items.count)..<controller.items.count, with: [row])
                await pause(16)
            }
            let text = await textUnderCursor()
            let said = await tell("return content of last phrase")
            if text.hasPrefix("Copy") || text.hasPrefix("Fork"), !said.contains(text) { wrong.append(text) }
        }
        // It says where it is a moment after it moves there.
        return wrong.count < 2 ? [] : ["VoiceOver was on buttons it hadn't said: \(wrong)"]
    }

    private func move(_ direction: String) async {
        await tell("tell vo cursor to move \(direction)")
        await pause(300)
    }

    /// Its first two words, which are different for each row and button.
    private func textUnderCursor() async -> String {
        await tell("return text under cursor of vo cursor")
            .split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
    }

    /// Whether the middle of `bounds`, which count from the top left of the screen, is in the window.
    private func isInWindow(_ bounds: String) -> Bool {
        let sides = bounds.split { !"-0123456789".contains($0) }.compactMap { Double($0) }
        guard sides.count == 4, let top = NSScreen.screens.first?.frame.maxY else { return false }
        return window.contentRect(forFrameRect: window.frame)
            .contains(CGPoint(x: (sides[0] + sides[2]) / 2, y: top - (sides[1] + sides[3]) / 2))
    }

    /// AppleScript can wait minutes for it to start, and leaves it on in the settings when it quits.
    private func turn(on: Bool) async {
        if !on { await tell("quit") }
        await output("/usr/bin/defaults", "write", "com.apple.universalaccess", "voiceOverOnOffKey", "-bool", "\(on)")
        guard on else { return }
        // Its welcome window would wait for a click.
        await output(
            "/usr/bin/defaults", "write", "com.apple.VoiceOverTraining", "doNotShowSplashScreen", "-bool", "true")
        await output("/bin/launchctl", "kickstart", "gui/\(getuid())/com.apple.VoiceOver")
    }

    @discardableResult
    private func tell(_ command: String, app: String = "VoiceOver") async -> String {
        await output(
            "/usr/bin/osascript", "-e", "with timeout of 3 seconds", "-e", "tell application \"\(app)\" to \(command)",
            "-e", "end timeout")
    }

    /// In a process of its own, as VoiceOver asks this one for its elements meanwhile.
    @discardableResult
    private func output(_ path: String, _ arguments: String...) async -> String {
        let (process, output) = (Process(), Pipe())
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { done in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { done.resume() }
        }
        return String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
    }
}

/// A row of a chat: a line, one with a button beside it, one with buttons below, or a tall block of code that scrolls
/// sideways, with a button above it. Some of those with buttons below are taller than the window.
private struct Message: AccessibleDisplayItem, Equatable {
    enum Kind { case line, beside, below, code }

    let index: Int
    let kind: Kind
    private let words: Int

    init(_ index: Int, words: Int? = nil) {
        self.index = index
        self.words = words ?? ([3, 5].contains(index % 6) ? 90 : 2)
        kind = [.line, .beside, .below, .code, .line, .below][index % 6]
    }

    var id: String { "r\(index)" }
    /// What VoiceOver should say for it.
    var reading: [String] {
        switch kind {
        case .line: ["Row \(index)"]
        case .beside: ["Row \(index)", "Copy \(index)"]
        case .below: ["Row \(index)", "Copy \(index)", "Fork \(index)"]
        case .code: ["Copy \(index)", "Row \(index)"]
        }
    }
    private var text: TextItem {
        TextItem(id: id, text: "Row \(index) " + String(repeating: "with a few words ", count: words))
    }

    struct Prepared: OverlayPreparedItem, ScrollableRegionPreparedItem {
        let text: any DisplayPreparedItem
        let width: CGFloat
        let index: Int
        let kind: Kind

        var size: CGSize {
            CGSize(width: width, height: text.size.height + (kind == .below ? 32 : kind == .code ? 28 : 0))
        }
        var scrollableRegion: DisplayScrollableRegion? {
            guard kind == .code else { return nil }
            return DisplayScrollableRegion(
                content: text, frame: CGRect(x: 0, y: 28, width: 300, height: text.size.height),
                contentWidth: text.size.width)
        }

        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            if kind != .code { text.draw(in: context, clip: clip, displayContext: displayContext) }
        }
        func overlaySlots() -> [DisplayOverlaySlot] {
            let names = kind == .line ? [] : kind == .below ? ["Copy", "Fork"] : ["Copy"]
            return names.enumerated().map { place, name in
                DisplayOverlaySlot(
                    id: name, reuseIdentifier: "button",
                    frame: CGRect(
                        x: kind == .below ? 16 + CGFloat(place) * 64 : 320, y: kind == .below ? text.size.height : 0,
                        width: 56, height: kind == .beside ? text.size.height : 24),
                    payload: "\(name) \(index)")
            }
        }
    }

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        text.accessibilityDescriptor(context: context)
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        text.estimatedSize(for: constraint, context: context)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        var room = constraint
        if kind == .beside { room.width = min(room.width, 312) }
        return Prepared(
            text: text.prepare(for: room, context: context, previous: nil), width: constraint.width, index: index,
            kind: kind)
    }
}

private final class Buttons: DisplayOverlayProvider {
    func makeOverlayView(reuseIdentifier: String) -> NSView { NSButton(title: "", target: nil, action: nil) }
    func configureOverlayView(_ view: NSView, for slot: DisplayOverlaySlot) {
        (view as? NSButton)?.title = slot.payload as? String ?? ""
    }
}
