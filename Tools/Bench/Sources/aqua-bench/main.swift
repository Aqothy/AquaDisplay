import AppKit
import CoreGraphics
import Foundation

@testable import AquaDisplay
@testable import AquaText

struct Row: SelectableDisplayItem, Equatable, Sendable {
    let id: String
    let text: String
    var groupID: String { id }
    var isSelectable: Bool { true }
    func isContentEqual(to other: any DisplayItem) -> Bool { (other as? Row) == self }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 40)
    }
    func prepare(for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?)
        -> any DisplayPreparedItem
    { EmptyPreparedItem(width: constraint.width, height: 40) }
    func selectableUTF16Length(context: DisplayContext) -> Int? { text.utf16.count }
    func selectableText(context: DisplayContext) -> String? { text }
}

struct Placeholder: ExpandableDisplayItem, SelectableDisplayItem, Equatable, Sendable {
    let id: String
    let parts: [String]
    var groupID: String { id }
    var isSelectable: Bool { true }
    func isContentEqual(to other: any DisplayItem) -> Bool { (other as? Placeholder) == self }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 80)
    }
    func prepare(for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?)
        -> any DisplayPreparedItem
    { EmptyPreparedItem(width: constraint.width, height: 80) }
    func expand(context: DisplayContext) -> [any DisplayItem] {
        parts.enumerated().map { Row(id: "\(id)#\($0)", text: $1) }
    }
    func selectableUTF16Length(context: DisplayContext) -> Int? { parts.joined(separator: "\n").utf16.count }
    func selectableText(context: DisplayContext) -> String? { parts.joined(separator: "\n") }
    func renderedSelectableText(context: DisplayContext) -> String? { parts.joined(separator: "\n") }
}

/// Median of `rounds` timings of `iterations` calls, in microseconds per call.
@MainActor func measure(_ name: String, iterations: Int, rounds: Int = 15, _ body: () -> Void) {
    for _ in 0..<max(1, iterations / 10) { body() }
    var samples: [Double] = []
    for _ in 0..<rounds {
        let start = ContinuousClock.now
        for _ in 0..<iterations { body() }
        let elapsed = ContinuousClock.now - start
        samples.append(Double(elapsed.components.attoseconds) / 1e12 / Double(iterations)
            + Double(elapsed.components.seconds) * 1e6 / Double(iterations))
    }
    samples.sort()
    print(String(format: "%-44@ %10.3f us  (min %.3f)", name as NSString, samples[samples.count / 2], samples[0]))
}

@MainActor func controller(_ items: [any DisplayItem]) -> DisplayController {
    let c = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
    c.setViewportWidth(600)
    c.setItems(items)
    return c
}

@MainActor func run() {
    let filter = CommandLine.arguments.dropFirst().first
    switch filter {
    case "equivalence": return runEquivalence()
    case "digest": return runDigest()
    case "fastpaths": return runFastPaths()
    case "groupmirror": return runGroupMirror()
    case "fontdraw": return runFontDraw(layoutOnly: false)
    case "fontlayout": return runFontDraw(layoutOnly: true)
    default: break
    }
    func on(_ name: String) -> Bool { filter == nil || name.contains(filter!) }
    var sink = 0

    if on("concurrentMap") {
        for n in [2, 8, 32] {
            let input = Array(0..<n)
            measure("concurrentMap n=\(n) cheap", iterations: 2000) {
                sink &+= concurrentMap(input) { $0 &* 31 }.count
            }
            let words = (0..<n).map { String(repeating: "word \($0) ", count: 40) }
            measure("concurrentMap n=\(n) string", iterations: 500) {
                sink &+= concurrentMap(words) { $0.utf8.count }.count
            }
        }
    }

    let paragraph = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 6)
    if on("selection") {
        let rows = (0..<2000).map { Row(id: "r\($0)", text: paragraph) as any DisplayItem }
        let plain = controller(rows)
        plain.setSelection(DisplaySelection(anchor: .init(itemID: "r10", offset: 3), focus: .init(itemID: "r11", offset: 9)))
        measure("selectedText two rows", iterations: 20000) { sink &+= plain.selectedText().utf8.count }
        measure("text(from:to:) two rows", iterations: 20000) {
            sink &+= plain.text(from: .init(itemID: "r10", offset: 3), to: .init(itemID: "r11", offset: 9)).utf8.count
        }
        plain.setSelection(DisplaySelection(anchor: .init(itemID: "r0", offset: 0), focus: .init(itemID: "r1999", offset: 9)))
        measure("selectedText 2000 rows", iterations: 100) { sink &+= plain.selectedText().utf8.count }

        var mixed: [any DisplayItem] = rows
        mixed[20] = Placeholder(id: "p20", parts: [paragraph, paragraph])
        mixed[22] = Placeholder(id: "p22", parts: [paragraph, paragraph])
        let few = controller(mixed)
        measure("text(from:to:) 2 placeholders in 10", iterations: 5000) {
            sink &+= few.text(from: .init(itemID: "r18", offset: 3), to: .init(itemID: "r27", offset: 9)).utf8.count
        }
        few.setSelection(DisplaySelection(anchor: .init(itemID: "r18", offset: 3), focus: .init(itemID: "r27", offset: 9)))
        measure("selectedText 2 placeholders in 10", iterations: 5000) { sink &+= few.selectedText().utf8.count }

        let placeholders = (0..<400).map { Placeholder(id: "p\($0)", parts: [paragraph, paragraph, paragraph]) as any DisplayItem }
        let many = controller(placeholders)
        measure("text(from:to:) 400 placeholders", iterations: 100) {
            sink &+= many.text(from: .init(itemID: "p0", offset: 0), to: .init(itemID: "p399", offset: 9)).utf8.count
        }
        many.setSelection(DisplaySelection(anchor: .init(itemID: "p0", offset: 0), focus: .init(itemID: "p399", offset: 9)))
        measure("selectedText 400 placeholders", iterations: 100) { sink &+= many.selectedText().utf8.count }
    }

    if on("selectall") {
        // Prepared text items: copy reads each item's current prepared text.
        let c = controller([])
        let items = (0..<3000).map { TextItem(id: "t\($0)", text: paragraph + " \($0)") as any DisplayItem }
        c.setItems(items)
        for (i, item) in items.enumerated() {
            let key = c.currentKey(forItemAt: i)
            c.storePreparedItem(
                PreparedEntry(itemID: item.id, key: key, content: item.prepare(for: key.constraint, context: c.context, previous: nil)))
        }
        measure("selectAll + selectedText, 3000 prepared items", iterations: 20) {
            c.selectAll()
            sink &+= c.selectedText().utf8.count
            c.setSelection(nil)
        }
        measure("text(from:to:) 3000 prepared items", iterations: 20) {
            sink &+= c.text(from: .init(itemID: "t0", offset: 0), to: .init(itemID: "t2999", offset: 5)).utf8.count
        }
    }
    if on("remembered") {
        let rows = (0..<50_000).map { Row(id: "r\($0)", text: "x") as any DisplayItem }
        let c = controller([])
        let sizes = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, CGSize(width: c.itemWidth, height: 55)) })
        let remembered = DisplayMeasuredSizes(width: c.itemWidth, themeVersion: c.appearance.themeVersion, itemSizes: sizes)
        measure("setItems 50k with remembered sizes", iterations: 3, rounds: 9) {
            c.setItems([])
            c.seedMeasuredSizes(remembered)
            c.setItems(rows)
            sink &+= c.items.count
        }
        let d = controller(rows)
        measure("seedMeasuredSizes 50k (apply)", iterations: 3, rounds: 9) {
            d.seedMeasuredSizes(remembered)
            sink &+= d.items.count
        }
    }
    if on("text") {
        let prose = (0..<40).map { _ in paragraph + "(see: https://example.com/a-b?x=1,2.5%) -- \"quoted\" $3.50 + 12,345.6 [note]; done!" }.joined(separator: " ")
        let variants = (0..<300).map { StyledText("\($0) " + prose, font: .system()) }
        var k = 0
        measure("prepare+layout ASCII prose 10KB (fresh)", iterations: 20) {
            k = (k + 1) % variants.count
            sink &+= TextLayoutEngine.layout(variants[k], width: 600).lines.count
        }
        let code = StyledText((0..<400).map { "    let value\($0) = compute(\($0), factor: 2.5) // comment \($0)" }.joined(separator: "\n"), font: .monospaced())
        measure("prepare+layout code 400 lines", iterations: 20) {
            sink &+= TextLayoutEngine.layout(code, width: 600).lines.count
        }
    }
    if on("hot") {
        // Paths the quality review touched: surrogate-aware fitting, attributed conversion, TextDiff.
        let emoji = StyledText(String(repeating: "👍🏽 family 👨‍👩‍👧 flag 🇺🇸 ", count: 200), font: .system())
        measure("prepare+layout emoji 9KB", iterations: 20) { sink &+= TextLayoutEngine.layout(emoji, width: 400).lines.count }
        let unbroken = StyledText(String(repeating: "a", count: 6000) + "👍🏽", font: .system())
        measure("prepare+layout 6000-char unbroken run", iterations: 20) {
            sink &+= TextLayoutEngine.layout(unbroken, width: 400).lines.count
        }
        let attributed = NSMutableAttributedString()
        for n in 0..<400 {
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.red]
            if n % 3 == 0 { attributes[.backgroundColor] = NSColor.yellow }
            if n % 5 == 0 { attributes[.link] = URL(string: "https://example.com/\(n)")! }
            attributed.append(NSAttributedString(string: "word\(n) 👍🏽 ", attributes: attributes))
        }
        measure("StyledText(attributedString:) 400 runs", iterations: 200) {
            sink &+= StyledText(attributedString: attributed, defaultFont: .system()).runs.count
        }
        let base = StyledText(paragraph + String(repeating: " café 👍🏽 naïve", count: 300), font: .system())
        let grown = StyledText(paragraph + String(repeating: " café 👍🏽 naïve", count: 300) + " more", font: .system())
        let before = TextLayoutEngine.layout(base, width: 500)
        let after = TextLayoutEngine.layout(grown, width: 500, previous: before.prepared)
        measure("TextDiff.unchangedHeight 6KB", iterations: 2000) { sink &+= Int(TextDiff.unchangedHeight(before, after)) }
    }
    if sink == 42 { print(sink) }
}

if CommandLine.arguments.dropFirst().first == "session" {
    Task { @MainActor in
        await runSession()
        exit(0)
    }
    RunLoop.main.run()
} else if CommandLine.arguments.dropFirst().first == "extreme" {
    Task { @MainActor in
        await runExtreme()
        exit(0)
    }
    RunLoop.main.run()
} else if CommandLine.arguments.dropFirst().first == "audit" {
    Task { @MainActor in
        await runAudit()
        exit(0)
    }
    RunLoop.main.run()
} else if CommandLine.arguments.dropFirst().first == "deep" {
    Task { @MainActor in
        await runDeepBench()
        exit(0)
    }
    RunLoop.main.run()
} else {
    MainActor.assumeIsolated { run() }
}
