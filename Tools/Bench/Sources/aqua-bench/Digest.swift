import AppKit
import CoreGraphics
import CoreText
import Foundation
import QuartzCore

@testable import AquaDisplay
@testable import AquaText

/// Runs seeded workloads through the public and internal API both builds share and prints one hash
/// per section; `DIGEST_OUT=<file>` also writes one hash per case, to find the first divergent case.
/// Two builds whose behavior is the same print the same lines.
@MainActor func runDigest() {
    var log = DigestLog()
    digestText(&log)
    digestAttributed(&log)
    digestController(&log)
    digestLayouts(&log)
    log.finish()
}

struct DigestLog {
    private var order: [String] = []
    private var sections: [String: (hash: FNV, count: Int)] = [:]
    private var perCase: [String] = []
    private var perCaseDirections: [String] = []

    mutating func record(_ section: String, _ text: String, directions: String = "") {
        var h = FNV()
        h.add(text)
        if sections[section] == nil { order.append(section) }
        sections[section, default: (FNV(), 0)].hash.add(String(h.value, radix: 16))
        sections[section, default: (FNV(), 0)].count += 1
        perCase.append("\(section) #\(sections[section]!.count): \(String(h.value, radix: 16))")
        perCaseDirections.append("\(section) #\(sections[section]!.count): \(directions)")
        let env = ProcessInfo.processInfo.environment
        if let dump = env["DIGEST_DUMP"], dump == "\(section)#\(sections[section]!.count)", let out = env["DIGEST_DUMP_OUT"] {
            try? text.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    func finish() {
        for name in order {
            let (hash, count) = sections[name]!
            print(String(format: "%-28@ %016llx  (%d cases)", name as NSString, hash.value, count))
        }
        if let path = ProcessInfo.processInfo.environment["DIGEST_OUT"] {
            try? perCase.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            try? perCaseDirections.joined(separator: "\n")
                .write(toFile: path + ".directions", atomically: true, encoding: .utf8)
        }
    }
}

struct FNV {
    private(set) var value: UInt64 = 0xCBF2_9CE4_8422_2325
    mutating func add(_ string: String) { add(bytes: Array(string.utf8)) }
    mutating func add(bytes: some Sequence<UInt8>) {
        for byte in bytes { value = (value ^ UInt64(byte)) &* 0x100_0000_01B3 }
        value = (value ^ 0xFF) &* 0x100_0000_01B3
    }
}

// MARK: - Text

/// Each paragraph's and hard line's resolved direction in `string` (as this build's scans resolve
/// it) and whether the bidi gate fires, to tell which digest cases a direction change explains.
func directionSignature(_ string: String) -> String {
    let ns = string as NSString
    var starts = [0]
    for i in 0..<ns.length where [0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029].contains(ns.character(at: i)) {
        starts.append(i + 1)
    }
    let gate = (0..<ns.length).contains { TextLayoutEngine.isBiDiCodeUnit(ns.character(at: $0)) }
    func letter(_ isRTL: Bool) -> String { isRTL ? "R" : "L" }
    return (gate ? "B:" : "-:") + starts.map { start in
        #if TWO_DIRECTION_SCANS
            letter(TextLayoutEngine.paragraphIsRTL(ns, startingAt: start))
                + letter(TextLayoutEngine.bidiParagraphIsRTL(ns, startingAt: start))
        #else
            String(repeating: letter(TextLayoutEngine.paragraphIsRTL(ns, startingAt: start)), count: 2)
        #endif
    }.joined(separator: ",")
}

private let words = [
    "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog.", "12,345.6", "$3.50", "(see", "note)", "--",
    "\"quoted\"", "'single'", "https://example.com/a-b?x=1,2&y=%20", "e.g.", "well-known", "x/y", "[ref]", "{a}",
    "100%", "#tag", "@user", "a\tb", "tab\t\tstop", "end!", "why?", "semi;colon", "a:b", "1/2", "-5", "+7", "€9",
    "café", "naïve", "日本語のテキストです。", "中文，标点。", "한국어 문장", "العربية نص", "עברית טקסט", "👍🏽", "👨‍👩‍👧",
    "🇺🇸🇯🇵", "e\u{301}", "Ω≈ç√", "Straße", "pneumonoultramicroscopicsilicovolcanoconiosis", "zero\u{200B}width",
    "non\u{00A0}breaking", "soft\u{00AD}hyphen", "ﬁ", "Ⅻ", "١٢٣", "x²", "—", "…", "«guillemets»", "„low“",
]

private func randomText(_ rng: inout SplitMix64) -> String {
    switch rng.next() % 8 {
    case 0:  // Code with indentation, tabs, and long lines.
        return (0..<Int(1 + rng.next() % 40)).map { n in
            String(repeating: rng.next() % 2 == 0 ? "    " : "\t", count: Int(rng.next() % 3))
                + "let value\(n) = compute(\(n), factor: 2.5) // \(words[Int(rng.next() % UInt64(words.count))])"
        }.joined(separator: "\n")
    case 1:  // One unbreakable run past the fitter's break window.
        return String(repeating: "a", count: Int(1500 + rng.next() % 4000)) + " tail"
    case 2:  // Long ASCII prose past the sliced-line threshold.
        return (0..<Int(100 + rng.next() % 600)).map { _ in words[Int(rng.next() % 26)] }.joined(separator: " ")
    case 3:  // Surrogate-heavy text at every length.
        return (0..<Int(1 + rng.next() % 300)).map { _ in ["👍🏽", "👨‍👩‍👧", "🇺🇸", "😀", "a", " "][Int(rng.next() % 6)] }
            .joined()
    default:
        let separators = [" ", " ", " ", "  ", "\n", "\n\n", "\t", ""]
        return (0..<Int(1 + rng.next() % 120)).map { _ in
            words[Int(rng.next() % UInt64(words.count))] + separators[Int(rng.next() % UInt64(separators.count))]
        }.joined()
    }
}

private let widths: [CGFloat] = [1, 20, 60, 121.5, 240, 400, 640, 1000, 4000]

private func describe(_ layout: TextLayout) -> String {
    var s = "size \(layout.size) truncated \(layout.isTruncated) width \(layout.availableWidth)\n"
    for line in layout.lines { s += String(reflecting: line) + "\n" }
    for d in layout.decorations { s += "deco \(d.kind) \(d.rect) \(String(reflecting: d.color))\n" }
    return s
}

private func render(_ layout: TextLayout) -> String {
    let width = max(1, min(1200, max(layout.size.width, layout.availableWidth.isFinite ? layout.availableWidth : 0)))
    let height = max(1, min(800, layout.size.height))
    let scale: CGFloat = 2
    let w = Int((width * scale).rounded(.up))
    let h = Int((height * scale).rounded(.up))
    guard
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return "no context" }
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)
    TextRenderer.draw(
        layout, at: .zero, clip: CGRect(x: 0, y: 0, width: width, height: height),
        colors: DisplayContext().colors, in: ctx)
    var hash = FNV()
    hash.add(bytes: UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: w * h * 4))
    return String(hash.value, radix: 16)
}

private func queries(_ layout: TextLayout, _ rng: inout SplitMix64) -> String {
    var s = ""
    let length = layout.length
    let offsets = [0, length, length / 2] + (0..<6).map { _ in Int(rng.next() % UInt64(length + 1)) }
    for o in offsets {
        s += "caret \(o) \(String(describing: layout.caretRect(for: o))) rtl \(String(describing: layout.isRightToLeft(at: o)))"
        s += " line \(String(describing: layout.lineIndex(forUTF16Offset: o)))\n"
    }
    for _ in 0..<4 {
        let a = Int(rng.next() % UInt64(length + 1))
        let b = Int(rng.next() % UInt64(length + 1))
        s += "rects \(min(a, b))..<\(max(a, b)) \(layout.selectionRects(for: min(a, b)..<max(a, b)))\n"
    }
    for _ in 0..<6 {
        let p = CGPoint(
            x: CGFloat(rng.next() % 1400) - 100, y: CGFloat(rng.next() % UInt64(max(1, layout.size.height) + 200)) - 100)
        s += "hit \(p) \(layout.offset(closestTo: p)) nearest \(String(describing: layout.lineIndex(nearestY: p.y)))"
        s += " link \(String(describing: layout.link(at: p)))\n"
    }
    return s
}

@MainActor private func digestText(_ log: inout DigestLog) {
    var rng = SplitMix64(seed: 2026)
    for _ in 0..<1200 {
        let string = randomText(&rng)
        let font: TextFont = rng.next() % 4 == 0 ? .monospaced(size: 12) : .system(size: CGFloat(11 + rng.next() % 10))
        let styled = StyledText(string, font: font)
        var options = TextLayoutOptions()
        options.lineSpacing = rng.next() % 2 == 0 ? 0 : 2
        options.wraps = rng.next() % 6 != 0
        options.maximumNumberOfLines = [0, 0, 0, 1, 3][Int(rng.next() % 5)]
        let width = widths[Int(rng.next() % UInt64(widths.count))]
        let layout = TextLayoutEngine.layout(styled, width: width, options: options)
        var text = describe(layout) + queries(layout, &rng)
        let other = widths[Int(rng.next() % UInt64(widths.count))]
        text += "resized \(other)\n" + describe(layout.resized(toWidth: other))
        // Incremental re-preparation, as streaming appends do, and the redraw it allows.
        let grown = StyledText(string + randomText(&rng).prefix(200), font: font)
        let next = TextLayoutEngine.layout(grown, width: width, options: options, previous: layout.prepared)
        let fresh = TextLayoutEngine.layout(grown, width: width, options: options)
        text += "grown\n" + describe(next) + "same as fresh \(describe(next) == describe(fresh))\n"
        text += "unchanged \(TextDiff.unchangedHeight(layout, next))\n"
        let directions = directionSignature(string) + " | " + directionSignature(grown.text)
        log.record("text layout+queries", text, directions: directions)
        log.record("text render", render(layout) + " " + render(next), directions: directions)
    }
}

// MARK: - Attributed strings

@MainActor private func digestAttributed(_ log: inout DigestLog) {
    var rng = SplitMix64(seed: 99)
    let colors: [NSColor] = [.red, .blue, .clear, NSColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 0.5), .labelColor]
    let fonts = [
        NSFont.systemFont(ofSize: 13), NSFont.boldSystemFont(ofSize: 15), NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
        NSFont(name: "Helvetica", size: 17)!,
    ]
    for _ in 0..<400 {
        let result = NSMutableAttributedString()
        for _ in 0..<Int(1 + rng.next() % 12) {
            var attributes: [NSAttributedString.Key: Any] = [:]
            if rng.next() % 2 == 0 { attributes[.font] = fonts[Int(rng.next() % UInt64(fonts.count))] }
            if rng.next() % 2 == 0 { attributes[.foregroundColor] = colors[Int(rng.next() % UInt64(colors.count))] }
            if rng.next() % 3 == 0 { attributes[.backgroundColor] = colors[Int(rng.next() % UInt64(colors.count))] }
            if rng.next() % 4 == 0 { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if rng.next() % 4 == 0 { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if rng.next() % 5 == 0 { attributes[.link] = URL(string: "https://example.com/\(rng.next() % 9)")! }
            if rng.next() % 5 == 0 { attributes[.kern] = CGFloat(rng.next() % 4) - 1 }
            if rng.next() % 5 == 0 { attributes[.baselineOffset] = CGFloat(rng.next() % 6) - 3 }
            if rng.next() % 6 == 0 {
                let paragraph = NSMutableParagraphStyle()
                paragraph.defaultTabInterval = CGFloat(20 + rng.next() % 40)
                attributes[.paragraphStyle] = paragraph
            }
            let piece = rng.next() % 3 == 0 ? "👍🏽e\u{301}" : words[Int(rng.next() % UInt64(words.count))]
            result.append(NSAttributedString(string: piece + " ", attributes: attributes))
        }
        let styled = StyledText(attributedString: result, defaultFont: .system())
        var text = ""
        for run in styled.runs {
            let name = CTFontCopyPostScriptName(run.font.font) as String
            text += "run \(run.range) \(name) \(CTFontGetSize(run.font.font)) tab \(run.tabInterval) "
            text += String(reflecting: run.style) + "\n"
        }
        let layout = TextLayoutEngine.layout(styled, width: 300)
        let directions = directionSignature(styled.text)
        log.record("attributed runs+layout", text + describe(layout) + "links \(layout.links)", directions: directions)
        log.record("attributed render", render(layout), directions: directions)
    }
}

// MARK: - Controller

@MainActor private func digestController(_ log: inout DigestLog) {
    var rng = SplitMix64(seed: 5)
    let c = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
    c.setViewportWidth(600)
    var items: [any DisplayItem] = []
    for n in 0..<240 {
        switch rng.next() % 5 {
        case 0: items.append(Placeholder(id: "p\(n)", parts: [randomText(&rng), randomText(&rng)].map { String($0.prefix(300)) }))
        case 1: items.append(Row(id: "r\(n)", text: String(randomText(&rng).prefix(400))))
        default: items.append(TextItem(id: "t\(n)", text: String(randomText(&rng).prefix(600))))
        }
    }
    c.setItems(items)
    let itemDirections = items.map { item -> String in
        switch item {
        case let text as TextItem: directionSignature(text.content.text)
        case let row as Row: directionSignature(row.text)
        case let placeholder as Placeholder: placeholder.parts.map(directionSignature).joined(separator: " | ")
        default: ""
        }
    }
    var sizes: [String: CGSize] = [:]
    for (index, item) in items.enumerated() {
        let key = c.currentKey(forItemAt: index)
        if item is TextItem {
            let content = item.prepare(for: key.constraint, context: c.context, previous: nil)
            c.storePreparedItem(PreparedEntry(itemID: item.id, key: key, content: content))
            sizes[item.id] = content.size
        } else {
            sizes[item.id] = CGSize(width: key.width, height: 40)
        }
    }
    c.setSizes(sizes)

    func randomPosition() -> TextPosition {
        let item = items[Int(rng.next() % UInt64(items.count))]
        let length = (item as? any SelectableDisplayItem)?.selectableUTF16Length(context: c.context) ?? 0
        return TextPosition(itemID: item.id, offset: Int(rng.next() % UInt64(length + 2)) - 1)
    }
    for _ in 0..<400 {
        let a = randomPosition()
        let b = randomPosition()
        var text = "text \(c.text(from: a, to: b).debugDescription)\n"
        text += "rects \(c.selectionRects(from: a, to: b))\n"
        text += "word \(String(describing: c.wordRange(around: a))) para \(String(describing: c.paragraphRange(around: b)))\n"
        text += "caret \(String(describing: c.caretRect(for: a)))\n"
        for step in [-3, -1, 1, 3] {
            text += "vertical \(step) \(String(describing: c.positionVertically(from: a, lineOffset: step)))\n"
        }
        c.setSelection(DisplaySelection(anchor: a, focus: b))
        text += "selected \(c.selectedText().debugDescription)\n"
        // The items the selection spans, and those vertical moves and rect bands can reach.
        let ends = [a, b].map { position in items.firstIndex { $0.id == position.itemID } ?? 0 }
        let window = max(0, ends.min()! - 4)...min(items.count - 1, ends.max()! + 4)
        log.record("controller selection", text, directions: window.map { itemDirections[$0] }.joined(separator: " / "))
    }
    let height = c.layout.frame(forItemAt: items.count - 1).maxY
    let mounter = DisplayItemMounter(container: CALayer())
    let appearance = DisplayAppearance.fallback
    for _ in 0..<200 {
        let top = CGFloat(rng.next() % UInt64(max(1, height)))
        let rect = CGRect(x: 0, y: top, width: 600, height: CGFloat(200 + rng.next() % 900))
        let accessible = c.accessibleItems(in: rect).map { "\($0.id) \($0.index) \($0.frame) \($0.label) \($0.role)" }
        mounter.invalidate()
        mounter.place(c, visible: rect, documentWidth: 600, appearance: appearance, scale: 2, showsContent: true)
        let mounted = (mounter.container.sublayers ?? []).compactMap { $0 as? DisplayItemLayer }
            .filter { !$0.isHidden }
            .map { "\($0.itemID ?? "-") \($0.frame) \($0.content.size)" }.sorted()
        log.record("controller mount+a11y", accessible.joined(separator: "\n") + "\n" + mounted.joined(separator: "\n"))
    }
}

// MARK: - Layouts

@MainActor private func digestLayouts(_ log: inout DigestLog) {
    var rng = SplitMix64(seed: 11)
    for round in 0..<300 {
        let count = Int(1 + rng.next() % 400)
        let heights = (0..<count).map { _ in CGFloat(1 + rng.next() % 300) }
        var layout: any DisplayLayout =
            round % 2 == 0
            ? ListLayout(maxWidth: rng.next() % 2 == 0 ? nil : 500, horizontalPadding: CGFloat(rng.next() % 30))
            : WaterfallLayout(
                columns: .adaptive(minimumWidth: CGFloat(80 + rng.next() % 200)),
                columnSpacing: CGFloat(rng.next() % 16), rowSpacing: CGFloat(rng.next() % 16))
        layout.setViewportWidth(CGFloat(100 + rng.next() % 1200))
        let width = layout.constraint(forViewportWidth: CGFloat(100 + rng.next() % 1200)).width
        layout.replaceSizes(in: 0..<0, with: heights.map { CGSize(width: width, height: $0) })
        for _ in 0..<5 {
            let at = Int(rng.next() % UInt64(layout.count))
            layout.setSizes([(index: at, size: CGSize(width: width, height: CGFloat(1 + rng.next() % 500)))])
        }
        layout.setViewportWidth(CGFloat(100 + rng.next() % 1200))
        let copy = layout
        var text = ""
        for i in 0..<count { text += "\(copy.frame(forItemAt: i))\n" }
        for _ in 0..<10 {
            let y = CGFloat(rng.next() % 20_000)
            text += "overlap \(copy.indices(overlapping: CGRect(x: 0, y: y, width: 2000, height: 700)))"
            text += " at \(String(describing: copy.index(at: CGPoint(x: 50, y: y))))"
            text += " closest \(String(describing: copy.indexClosest(to: CGPoint(x: 900, y: y))))\n"
        }
        log.record("layouts", text)
    }
}
