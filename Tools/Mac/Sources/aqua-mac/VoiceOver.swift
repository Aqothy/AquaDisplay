import AppKit
import AquaDisplay
import AquaText
import SwiftUI

/// VoiceOver must read every row and its buttons in order with VO-Right, also those below the window, and must stay on a
/// button that scrolls away, and go on from there, as in a table view. It must say what it says for Apple's views. Needs "Allow VoiceOver to be controlled with AppleScript", in VoiceOver
/// Utility. Turns VoiceOver off again.
@MainActor final class VoiceOver {
    private let buttons = Buttons()
    private var signals: [any DispatchSourceSignal] = []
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
        if !wasOn {
            // Stopped early, it must not leave VoiceOver on.
            for name in [SIGINT, SIGTERM] {
                signal(name, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: name, queue: .main)
                source.setEventHandler { [self] in
                    Task {
                        await turn(on: false)
                        exit(1)
                    }
                }
                source.resume()
                signals.append(source)
            }
            await turn(on: true)
        }
        // It starts on a row, inside its text, or on something around the rows, and can't always tell at first.
        // So go into a row's text, and out again onto the row.
        await goInto("Row")
        await move("into item")
        await move("out of item")
        let failures = await readsInOrder(rows) + staysOnItsButton(controller) + soundsLikeApplesViews()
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
        let button = await textUnderCursor()
        guard button.hasPrefix("Copy") else { return ["VoiceOver got to no button"] }
        controller.jumpToEnd()
        var places: [String] = []
        for index in 60..<76 {
            for words in 1...30 {
                let row = Message(index, words: words * 3)
                controller.replaceItems(min(index, controller.items.count)..<controller.items.count, with: [row])
                await pause(16)
            }
            places.append(await textUnderCursor())
        }
        let rows = (0..<76).flatMap { Message($0).reading }
        for _ in 0..<4 {
            await move("right")
            places.append(await textUnderCursor())
        }
        let next = rows[(rows.firstIndex(of: button) ?? 0)...].dropFirst().prefix(4)
        return places == Array(repeating: button, count: 16) + next ? [] : ["VoiceOver was on \(button), then on \(places)"]
    }

    /// A heading, a text with two links, and a line, in Apple's views and then in ours, where the second link is a chip.
    private func soundsLikeApplesViews() async -> [String] {
        let text = NSMutableAttributedString(
            string: "Read the docs and the guide now", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        for word in ["docs", "guide"] {
            text.addAttribute(.link, value: "https://swift.org/\(word)", range: (text.string as NSString).range(of: word))
        }
        let apples = ScrollView {
            VStack(alignment: .leading) {
                Text("Chapter").accessibilityAddTraits(.isHeader).accessibilityHeading(.h2)
                Label(text: text)
                Text("Last line")
            }
        }
        let guide = (text.string as NSString).range(of: "guide")
        let font = TextFont.system(size: 13)
        var styled = StyledText("Read the ", font: font)
        let links = ["docs", "guide"].map { URL(string: "https://swift.org/\($0)").map { styled.link($0) } }
        styled.append("docs", font: font, style: TextRunStyle(linkIndex: links[0]))
        styled.append(" and the ", font: font)
        let chip = TextAttachment(size: CGSize(width: 40, height: 14), centeredIn: font, text: "guide")
        styled.append(chip, font: font, style: TextRunStyle(linkIndex: links[1]))
        styled.append((text.string as NSString).substring(from: guide.upperBound), font: font)
        let controller = DisplayController()
        controller.setItems([
            Heading(text: TextItem(id: "heading", text: "Chapter")),
            TextItem(id: "text", styledText: styled),
            TextItem(id: "line", text: "Last line"),
        ])
        var tapped: [URL?] = []
        let ours = DisplayView(
            controller: controller,
            onTapItem: { id, point in
                let frame = controller.items.firstIndex { $0.id == id }.map(controller.layout.frame(forItemAt:)) ?? .null
                tapped.append(controller.link(atDocumentPoint: CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)))
                return true
            })
        var said: [[String]] = []
        for view in [NSHostingView(rootView: AnyView(apples)), NSHostingView(rootView: AnyView(ours))] {
            window.contentView = view
            await goInto("Chapter")
            var phrases: [String] = []
            for step in ["right", "into item", "right", "right", "right", "out of item", "right", "left", "left"] {
                await move(step)
                phrases.append(await lastPhrase())
            }
            for command in ["find next link", "find next link", "find previous link", "find previous heading"] {
                await tell("tell commander to perform command \"\(command)\"")
                await pause(500)
                phrases.append(await lastPhrase())
            }
            said.append(phrases)
        }
        for step in ["right", "into item"] { await move(step) }
        // Several, as one lost now and then has gone unseen.
        for (word, way) in Array(repeating: [("guide", "right"), ("docs", "left")], count: 6).joined() {
            for _ in 0..<8 where await lastPhrase() != word { await move(way) }
            await tell("tell vo cursor to perform action")
            await pause(500)
        }
        let pressed = Array(repeating: ["guide", "docs"], count: 6).joined().map { URL(string: "https://swift.org/\($0)") }
        return (said[0] == said[1] ? [] : ["VoiceOver says \(said[0]) for Apple's views, and \(said[1]) for ours"])
            + (tapped == pressed ? [] : ["VoiceOver's presses on two links, by turns, opened \(tapped)"])
    }

    /// Moves in until VoiceOver is on something that begins with `text`.
    private func goInto(_ text: String) async {
        for _ in 0..<20 where await !textUnderCursor().hasPrefix(text) {
            // An app started from a terminal may not bring itself to the front.
            await tell("set frontmost of (first process whose unix id is \(getpid())) to true", app: "System Events")
            await pause(500)
            await move("into item")
        }
    }

    private func lastPhrase() async -> String {
        await tell("return content of last phrase").trimmingCharacters(in: .whitespacesAndNewlines)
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

/// A row of a chat: a line, one with a button beside it, one with a button in its text, one with buttons below, or a tall
/// block of code that scrolls sideways, with a button above it. Some of those with buttons below are taller than the window.
private struct Message: AccessibleDisplayItem, Equatable {
    enum Kind { case line, beside, inside, below, code }

    let index: Int
    let kind: Kind
    private let words: Int

    init(_ index: Int, words: Int? = nil) {
        self.index = index
        self.words = words ?? ([3, 5].contains(index % 8) ? 90 : 2)
        kind = [.line, .beside, .below, .code, .inside, .below, .line, .inside][index % 8]
    }

    var id: String { "r\(index)" }
    /// What VoiceOver should say for it.
    var reading: [String] {
        switch kind {
        case .line: ["Row \(index)"]
        case .beside, .inside: ["Row \(index)", "Copy \(index)"]
        case .below: ["Row \(index)", "Copy \(index)", "Fork \(index)"]
        case .code: ["Copy \(index)", "Row \(index)"]
        }
    }
    private var text: TextItem {
        let (start, font) = ("Row \(index) " + String(repeating: "with a few words ", count: words), TextFont.system())
        guard kind == .inside else { return TextItem(id: id, text: start) }
        // In the first line, or in the second of more.
        var text = StyledText(index % 8 == 4 ? "Row \(index) " : start, font: font)
        let button = AttachedView(reuseIdentifier: "button", payload: "Copy \(index)")
        text.append(TextAttachment(size: CGSize(width: 76, height: 16), centeredIn: font, text: "Copy", content: button), font: font)
        text.append(index % 8 == 4 ? " and more" : " " + String(repeating: "and more of them ", count: 12), font: font)
        return TextItem(id: id, styledText: text)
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
            if kind == .inside { return (text as? any OverlayPreparedItem)?.overlaySlots() ?? [] }
            let names = kind == .line ? [] : kind == .below ? ["Copy", "Fork"] : ["Copy"]
            return names.enumerated().map { place, name in
                DisplayOverlaySlot(
                    id: name, reuseIdentifier: "button",
                    frame: CGRect(
                        x: kind == .below ? 16 + CGFloat(place) * 80 : 320, y: kind == .below ? text.size.height : 0,
                        width: 76, height: kind == .beside ? text.size.height : 24),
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

private struct Label: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(labelWithAttributedString: text)
        label.allowsEditingTextAttributes = true
        label.isSelectable = true
        return label
    }
    func updateNSView(_ view: NSTextField, context: Context) {}
}

private struct Heading: AccessibleDisplayItem, Equatable {
    let text: TextItem
    var id: String { text.id }

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        DisplayAccessibilityDescriptor(label: text.content.text, role: .heading(level: 2))
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        text.estimatedSize(for: constraint, context: context)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        text.prepare(for: constraint, context: context, previous: previous)
    }
}

private final class Buttons: DisplayOverlayProvider {
    func makeOverlayView(reuseIdentifier: String) -> NSView { NSButton(title: "", target: nil, action: nil) }
    func configureOverlayView(_ view: NSView, for slot: DisplayOverlaySlot) {
        (view as? NSButton)?.title = slot.payload as? String ?? ""
    }
}
