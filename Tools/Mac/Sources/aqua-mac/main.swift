import AppKit
import AquaDisplay

// Checks what the package tests can't, in a real window:
//   aqua-mac storm [seed]   streams, scrolls, drags, and resizes under AppKit's own event loop
//   aqua-mac document [MB]  measures opening, scrolling, and resizing a huge Markdown document
//   aqua-mac voiceover      walks the Mac's VoiceOver through a list, speaking while it runs

let app = NSApplication.shared
let arguments = CommandLine.arguments.dropFirst()
Task {
    let failures =
        switch arguments.first {
        case "storm": await Storm(seed: arguments.dropFirst().first.flatMap { UInt64($0) } ?? 0).run(steps: 400)
        case "document": await LongDocument(megabytes: arguments.dropFirst().first.flatMap { Int($0) } ?? 10).run()
        case "voiceover": await VoiceOver().run()
        default: ["usage: aqua-mac storm [seed] | document [MB] | voiceover"]
        }
    print(failures.isEmpty ? "PASSED" : failures.joined(separator: "\n"))
    exit(failures.isEmpty ? 0 : 1)
}
app.run()
