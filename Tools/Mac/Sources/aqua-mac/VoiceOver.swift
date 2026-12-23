import AppKit
import AquaDisplay

/// VoiceOver must read every row in order with VO-Right, also those below the window. Needs "Allow
/// VoiceOver to be controlled with AppleScript", in VoiceOver Utility. Turns VoiceOver off again.
@MainActor final class VoiceOver {
    private let list = Window(size: CGSize(width: 420, height: 240))

    func run() async -> [String] {
        list.controller.setItems((0..<60).map { TextItem(id: "r\($0)", text: "Row \($0) with a few words") })
        NSApp.setActivationPolicy(.regular)
        list.window.makeKeyAndOrderFront(nil)
        list.window.makeFirstResponder(list.document)
        // An app started from a terminal may not bring itself to the front.
        await tell("set frontmost of (first process whose unix id is \(getpid())) to true", app: "System Events")
        let wasOn = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.VoiceOver").isEmpty
        if !wasOn { await turn(on: true) }
        for _ in 0..<20 where await tell("return text under cursor of vo cursor").isEmpty { await pause(500) }
        // It starts on a row, inside its text, or on something around the rows, and can't always tell at first.
        // So go into a row's text, and out again onto the row.
        for _ in 0..<4 where await rowUnderCursor() == nil { await move("into item") }
        await move("into item")
        await move("out of item")
        var rows: [Int?] = []
        for _ in 0..<25 {
            rows.append(await rowUnderCursor())
            await move("right")
        }
        if !wasOn { await turn(on: false) }
        let first = rows[0] ?? 0
        return rows == Array(first..<(first + rows.count)) ? [] : ["VoiceOver read rows \(rows)"]
    }

    private func move(_ direction: String) async {
        await tell("tell vo cursor to move \(direction)")
        await pause(300)
    }

    private func rowUnderCursor() async -> Int? {
        let words = await tell("return text under cursor of vo cursor").split(separator: " ")
        return words.first == "Row" ? words.dropFirst().first.flatMap { Int($0) } : nil
    }

    /// AppleScript can wait minutes for it to start, and leaves it on in the settings when it quits.
    private func turn(on: Bool) async {
        if !on { await tell("quit") }
        await output("/usr/bin/defaults", "write", "com.apple.universalaccess", "voiceOverOnOffKey", "-bool", "\(on)")
        if on { await output("/bin/launchctl", "kickstart", "gui/\(getuid())/com.apple.VoiceOver") }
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
