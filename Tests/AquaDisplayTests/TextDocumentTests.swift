import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay
@testable import AquaText

/// Checks the text document that selection, `UITextInput`, and copying share against a flat string:
/// each selectable item's text, joined by newlines.
@Suite(.serialized)
@MainActor
struct TextDocumentTests {
    private static let texts = [
        "Plain words that wrap onto a second line when the view is narrow enough.", "e\u{301}te\u{301} 👩🏽‍💻 end",
        "two\nlines", "", "日本語のテキスト。改行も必要です。", "مرحبا بالعالم and back", "a\r\nb", "x",
    ]

    /// A settled host over random items, and the flat string they should read as.
    @MainActor private struct Document {
        let rig: HostRig
        var flat = ""
        var starts: [String: Int] = [:]
        var controller: DisplayController { rig.controller }

        init(_ rng: inout TestRNG) async {
            var items: [any DisplayItem] = []
            for i in 0..<rng.int(in: 2..<12) {
                let id = "i\(i)"
                let text: String
                switch rng.int(in: 0..<10) {
                case 0..<2:
                    text = "let a = 1\n" + String(repeating: "wide ", count: 30)
                    items.append(WideCodeTestItem(id: id, code: text))
                case 2..<4:
                    let columns = ["left cell that wraps", "right", "third one"].shuffled(using: &rng)
                    let item = ColumnsTestItem(
                        id: id, columns: Array(columns.prefix(rng.int(in: 2..<4))), hasHitRects: rng.chance(50))
                    text = item.text
                    items.append(item)
                default:
                    text = rng.pick(TextDocumentTests.texts)
                    let isSelectable = rng.chance(70)
                    items.append(TextItem(id: id, text: text, isSelectable: isSelectable))
                    guard isSelectable else { continue }
                }
                if !starts.isEmpty { flat += "\n" }
                starts[id] = flat.utf16.count
                flat += text
            }
            let controller = DisplayController(
                configuration: DisplayConfiguration(layout: ListLayout(horizontalPadding: 10)))
            controller.setItems(items)
            rig = HostRig(controller: controller, size: CGSize(width: 260, height: 2_000))
            let error = await rig.settle()
            #expect(error == nil)
        }

        func offset(_ position: TextPosition) -> Int { (starts[position.itemID] ?? 0) + position.offset }

        func randomPosition(_ rng: inout TestRNG) -> TextPosition? {
            guard let (id, _) = starts.sorted(by: { $0.value < $1.value }).randomElement(&rng),
                let index = controller.index(forItemID: id), let text = controller.selectableText(ofItemAt: index)
            else { return nil }
            let at = rng.int(in: 0..<(text.utf16.count + 1))
            return TextPosition(itemID: id, offset: TextLayoutEngine.clusterStart(in: text, at: at))
        }

        func slice(_ range: Range<Int>) -> String {
            (flat as NSString).substring(with: NSRange(location: range.lowerBound, length: range.count))
        }
    }

    @Test(arguments: 0..<UInt64(12))
    func positionsMatchAFlatString(seed: UInt64) async {
        var rng = TestRNG(seed: 0xD0C0_0000 ^ seed)
        let document = await Document(&rng)
        defer { document.rig.detach() }
        let controller = document.controller
        let flat = document.flat as NSString
        for _ in 0..<60 {
            guard let a = document.randomPosition(&rng), let b = document.randomPosition(&rng) else { return }
            let (from, to) = (document.offset(a), document.offset(b))
            #expect(controller.offset(from: a, to: b) == to - from)
            #expect(controller.isBefore(a, b) == (from < to))
            if from <= to { #expect(controller.text(from: a, to: b) == document.slice(from..<to)) }

            // A move lands on its target, or past the character it would split.
            let delta = rng.int(in: -30..<31)
            let target = from + delta
            guard let moved = controller.position(from: a, offset: delta) else {
                #expect(target < 0 || target > flat.length)
                continue
            }
            let landed = document.offset(moved)
            if target > 0, target < flat.length, !TextLayoutEngine.startsCluster(flat, at: target) {
                let cluster = TextLayoutEngine.clusterRange(in: flat, at: target)
                #expect(landed == (delta > 0 ? NSMaxRange(cluster) : cluster.location))
            } else {
                #expect(landed == target)
            }
        }
    }

    @Test(
        arguments: 0..<UInt64(6 * max(1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)))
    func caretsAndHitsAgree(seed: UInt64) async {
        var rng = TestRNG(seed: 0xCA7E_0000 ^ seed)
        let document = await Document(&rng)
        defer { document.rig.detach() }
        let controller = document.controller
        for _ in 0..<40 {
            guard let position = document.randomPosition(&rng) else { return }
            guard let caret = controller.caretRect(for: position) else {
                Issue.record("no caret for \(position)")
                continue
            }
            // Hitting a caret finds a position drawn in the same place (two can share one at a
            // direction change). An empty item has no text to hit.
            let index = controller.index(forItemID: position.itemID)
            if index.flatMap(controller.selectableLength(ofItemAt:)) != 0 {
                let point = CGPoint(x: caret.minX, y: caret.midY)
                let hit = controller.textPosition(atDocumentPoint: point).flatMap { controller.caretRect(for: $0) }
                #expect(
                    hit.map { abs($0.minX - caret.minX) < 1 && abs($0.midY - caret.midY) < 1 } == true, "\(position)")
            }

            // Moving down goes to a lower line until the last, and back up returns to this one.
            guard position != controller.lastTextPosition else { continue }
            guard let below = controller.positionVertically(from: position, lineOffset: 1),
                let lower = controller.caretRect(for: below)
            else {
                Issue.record("stuck at \(position)")
                continue
            }
            if below == controller.lastTextPosition { continue }
            #expect(lower.midY > caret.midY, "\(position) -> \(below)")
            // A row of columns is entered at the one nearest the caret, which short text moves.
            if index.map({ controller.items[$0] is ColumnsTestItem }) == true, abs(lower.minX - caret.minX) > 0.01 { continue }
            let back = controller.positionVertically(from: below, lineOffset: -1).flatMap { controller.caretRect(for: $0) }
            #expect(back.map { abs($0.midY - caret.midY) < 1 } == true, "\(position) -> \(below)")
        }
    }

    @Test(arguments: 0..<UInt64(8))
    func unitsAroundAPositionContainIt(seed: UInt64) async {
        var rng = TestRNG(seed: 0x3047_0000 ^ seed)
        let document = await Document(&rng)
        defer { document.rig.detach() }
        let controller = document.controller
        for _ in 0..<40 {
            guard let position = document.randomPosition(&rng) else { return }
            let units = [
                controller.characterRange(around: position), controller.wordRange(around: position),
                controller.paragraphRange(around: position),
            ]
            for unit in units {
                guard let unit else {
                    Issue.record("no unit around \(position)")
                    continue
                }
                #expect(unit.anchor.itemID == position.itemID && unit.focus.itemID == position.itemID)
                #expect(unit.anchor.offset <= position.offset && position.offset <= unit.focus.offset)
            }
            if let paragraph = units[2] {
                let hasNewline = controller.text(from: paragraph.anchor, to: paragraph.focus).contains { $0.isNewline }
                #expect(!hasNewline)
            }
        }
    }

    /// Selection highlights cover exactly the selected text: hitting inside one lands in the range.
    @Test(arguments: 0..<UInt64(12))
    func selectionRectsCoverTheSelectedText(seed: UInt64) async {
        var rng = TestRNG(seed: 0x5E1E_C700 ^ seed)
        let document = await Document(&rng)
        defer { document.rig.detach() }
        let controller = document.controller
        for _ in 0..<20 {
            guard let a = document.randomPosition(&rng), let b = document.randomPosition(&rng) else { return }
            controller.setSelection(DisplaySelection(anchor: a, focus: b))
            let range = min(document.offset(a), document.offset(b))..<max(document.offset(a), document.offset(b))
            let rects = controller.currentSelectionRects()
            #expect(controller.firstSelectionRect() == rects.first)
            #expect(controller.hasNonEmptySelection == !range.isEmpty)
            if range.isEmpty { #expect(rects.isEmpty) }
            for rect in rects where rect.width > 2 {
                #expect(controller.hasSelectionRect(near: CGPoint(x: rect.midX, y: rect.midY)))
                guard let hit = controller.textPosition(atDocumentPoint: CGPoint(x: rect.midX, y: rect.midY)) else {
                    Issue.record("nothing under \(rect)")
                    continue
                }
                #expect(range.lowerBound <= document.offset(hit) && document.offset(hit) <= range.upperBound)
            }
            // UIKit draws its handles on the bands that start and end the selection.
            let ordered = document.offset(a) <= document.offset(b) ? (a, b) : (b, a)
            let bands = controller.columnSelectionRects(from: ordered.0, to: ordered.1)
            #expect(bands.filter(\.isStart).count == 1 && bands.filter(\.isEnd).count == 1)
            let first = controller.columnSelectionRects(from: ordered.0, to: ordered.1, firstOnly: true)
            #expect(first.first?.rect == bands.first?.rect)
        }
    }
}

extension Array {
    fileprivate func randomElement(_ rng: inout TestRNG) -> Element? { isEmpty ? nil : self[rng.int(in: 0..<count)] }
}

extension TextLayoutEngine {
    /// The start of the character at `offset`, or the end of `text`.
    fileprivate static func clusterStart(in text: String, at offset: Int) -> Int {
        let ns = text as NSString
        return offset >= ns.length || startsCluster(ns, at: offset) ? min(offset, ns.length) : clusterRange(in: ns, at: offset).location
    }
}
