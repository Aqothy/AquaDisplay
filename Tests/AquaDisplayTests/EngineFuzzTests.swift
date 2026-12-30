import CoreGraphics
import CoreText
import Foundation
import QuartzCore
import Testing

@testable import AquaDisplay
@testable import AquaText

struct EngineFuzzTests {
    @MainActor
    @Test(arguments: 0..<3)
    func preparedTextMatchesCoreTextLineBreaksAcrossScripts(seed: UInt64) {
        var rng = TestRNG(seed: 0xF022_0001 ^ seed)
        let bodyFont = TestFonts.body
        let boldFont = TestFonts.body.with(bold: true, italic: false)
        let codeFont = TestFonts.code
        // Fonts with ASCII ligatures and kerning.
        let namedFonts = ["ArialRoundedMTBold", "Didot", "Futura-Medium", "Georgia", "Zapfino"].map {
            TextFont(font: CTFontCreateWithName($0 as CFString, 15, nil))
        }
        // The Core Text side of this test splits paragraphs only at newlines, and gives a tab that doesn't
        // fit after spaces a blank line, which only some fonts do here.
        // Some iPhones space Latin letters from ideographs, except at the start of a line, where the width here
        // still counts that gap of an eighth of the font size: a space keeps them apart.
        let pieces = HardText.pieces.filter { !["\u{2028}", "\t"].contains($0) }.map { $0 == "日本語" ? "日本語 " : $0 }
        // ASCII is measured and drawn without Core Text, so a third of the texts are ASCII only.
        let asciiPieces = pieces.filter { $0.utf8.allSatisfy { $0 < 0x80 } }
        let widths: [CGFloat] = [48, 120, 240, 420, 680]
        let iterations = 200 * fuzzScale

        for _ in 0..<iterations {
            var styled = StyledText()
            let count = rng.int(in: 3..<24)
            let isASCIIOnly = rng.int(in: 0..<3) == 0
            for _ in 0..<count {
                let piece = rng.pick(isASCIIOnly ? asciiPieces : pieces)
                let font: TextFont =
                    switch rng.int(in: 0..<8) {
                    case 0: boldFont
                    case 1: codeFont
                    case 2, 3: rng.pick(namedFonts)
                    default: bodyFont
                    }
                styled.append(piece, font: font, style: TextRunStyle())
            }
            let opts = TextLayoutOptions(lineSpacing: 2)
            let prepared = PreparedText(styled, options: opts)
            let ns = styled.text as NSString
            let units = Array(styled.text.utf16)
            func isInvisible(_ unit: UInt16) -> Bool { FontTable.isTrailingIgnorable(unit) && !TextLayoutEngine.endsLine(unit) }
            // Paragraphs as AquaText lays them out, each with its newline. Core Text resolves
            // their direction itself.
            var paragraphs: [Range<Int>] = []
            var start = 0
            for i in 0..<ns.length where ns.character(at: i) == 0x0A {
                paragraphs.append(start..<(i + 1))
                start = i + 1
            }
            if start < ns.length { paragraphs.append(start..<ns.length) }
            let typesetters = paragraphs.map {
                CTTypesetterCreateWithAttributedString(
                    StyledText.attributedSlice(of: ns, range: $0, runs: styled.runs))
            }

            for width in widths {
                let layout = prepared.fit(width: width)
                // Coverage invariant: lines partition 0..<length continuously.
                var cursor = 0
                for line in layout.lines {
                    #expect(line.range.lowerBound == cursor)
                    #expect(line.range.upperBound > line.range.lowerBound)
                    #expect(line.height > 0)
                    #expect(line.width.isFinite)
                    cursor = line.range.upperBound
                }
                #expect(cursor == styled.length)

                // Each paragraph breaks where CTTypesetter breaks it, and each line is as wide
                // as Core Text sets it, trailing whitespace excluded.
                var expected: [(range: Range<Int>, widths: [CGFloat])] = []
                var indentsLine = false
                for (paragraph, typesetter) in zip(paragraphs, typesetters) {
                    let paraIsRTL = TextLayoutEngine.paragraphIsRTL(ns, startingAt: paragraph.lowerBound)
                    var offset = 0
                    while offset < paragraph.count {
                        let len = CTTypesetterSuggestLineBreak(typesetter, offset, Double(width))
                        guard len > 0 else { break }
                        let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: len))
                        let lower = paragraph.lowerBound + offset
                        let shown = units[lower..<(lower + len)].drop(while: isInvisible)
                        if offset > 0, shown.startIndex > lower, let first = shown.first, FontTable.isTrailingWhitespace(first) {
                            indentsLine = true
                        }
                        // Core Text moves invisible characters that don't fit to a line of their own, which
                        // would show as a blank line. A non-breaking space is only one if no word follows.
                        let end = units[lower..<(lower + len)].contains(0xA0) ? paragraph.upperBound : lower + len
                        if offset > 0, visibleEnd(in: units, from: lower, to: end) == lower {
                            expected[expected.count - 1].range = expected[expected.count - 1].range.lowerBound..<(lower + len)
                        } else {
                            var widths = line.visibleWidths(isRTL: paraIsRTL)
                            // Core Text mostly, but not always, kerns the end of a line with the start of the next.
                            if lower + len < paragraph.upperBound {
                                func width(_ range: Range<Int>) -> CGFloat {
                                    let text = StyledText.attributedSlice(of: ns, range: range, runs: styled.runs)
                                    return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)
                                }
                                widths.append(width(lower..<(lower + len + 1)) - width((lower + len)..<(lower + len + 1)))
                            }
                            expected.append((lower..<(lower + len), widths))
                        }
                        offset += len
                    }
                }
                // Core Text can start a line with an invisible character and the spaces after it. They end the line
                // before it here, so the rest of the line has more room.
                if indentsLine { continue }
                let context = "width=\(width) text=\(styled.text.debugDescription)"
                /// Core Text may start a line with an invisible character and the spaces after it, which belong
                /// to the end of the line before.
                func visible(_ range: Range<Int>) -> Range<Int> {
                    let end = visibleEnd(in: units, from: range.lowerBound, to: range.upperBound)
                    guard isInvisible(units[range.lowerBound]) else { return range.lowerBound..<end }
                    let start = range.first { !FontTable.isInvisibleAtLineEnd(units[$0]) } ?? end
                    return start..<max(start, end)
                }
                #expect(layout.lines.map { visible($0.range) } == expected.map { visible($0.range) }, "\(context)")
                // Core Text counts a space before an invisible character in the width.
                for (line, core) in zip(layout.lines, expected) where line.range == core.range {
                    let end = visibleEnd(in: units, from: line.range.lowerBound, to: line.range.upperBound)
                    if units[end..<line.range.upperBound].contains(where: isInvisible) { continue }
                    #expect(core.widths.contains { abs(line.width - $0) <= 0.01 }, "line \(line.range) \(context)")
                }
            }
        }
    }

    @MainActor
    @Test(arguments: 0..<2)
    func selectionOffsetsAndNavigationStayConsistent(seed: UInt64) {
        var rng = TestRNG(seed: 0x5E1E_C700 ^ seed)
        let config = DisplayConfiguration(
            laysOutItems: true,
            scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false))
        let controller = DisplayController(configuration: config)
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 480, height: 400)))
        let samples = [
            "Hello world",
            "Emoji 👩🏽‍💻 and flags 🇨🇦",
            "مرحبا بالعالم test",
            "Multiple\nlines\nin one item",
            "café naïve résumé",
        ]
        var items: [any DisplayItem] = []
        for idx in 0..<12 {
            if idx.isMultiple(of: 4) {
                items.append(
                    TestTextItem(id: "non-\(idx)", text: "Header \(idx)", isSelectable: false))
            } else {
                items.append(
                    TestTextItem(
                        id: "sel-\(idx)", text: rng.pick(samples), selectionGroupID: "g\(idx / 3)"))
            }
        }
        controller.setItems(items)
        controller.attach(host)
        controller.ensureVisibleItemsReady(in: CGRect(x: 0, y: 0, width: 480, height: 5_000))

        let selectableIndices = controller.items.indices.filter {
            controller.isSelectable(controller.items[$0])
        }
        func randomPosition() -> TextPosition {
            let idx = rng.pick(selectableIndices)
            let len = controller.selectableLength(ofItemAt: idx) ?? 0
            var offset = rng.int(in: 0..<(len + 1))
            if offset > 0, offset < len, let text = controller.selectableText(ofItemAt: idx) {
                let ns = text as NSString
                if !TextLayoutEngine.startsCluster(ns, at: offset) {
                    offset = TextLayoutEngine.clusterRange(in: ns, at: offset).location
                }
            }
            return TextPosition(itemID: controller.items[idx].id, offset: offset)
        }
        for _ in 0..<(30 * fuzzScale) {
            let posA = randomPosition()
            let posB = randomPosition()

            let ab = controller.offset(from: posA, to: posB)
            let ba = controller.offset(from: posB, to: posA)
            #expect(ab == -ba)

            let ordered = controller.isBefore(posA, posB) == true ? (posA, posB) : (posB, posA)
            let slice = controller.text(from: ordered.0, to: ordered.1)
            #expect(slice.utf16.count == controller.offset(from: ordered.0, to: ordered.1))

            if ordered.0 != ordered.1 {
                let colRects = controller.columnSelectionRects(
                    from: ordered.0, to: ordered.1, scrollX: { _ in 0 })
                #expect(!colRects.isEmpty)
                #expect(colRects.filter(\.isStart).count <= 1)
                #expect(colRects.filter(\.isEnd).count <= 1)
            }
        }
    }

    @MainActor
    @Test func bandLayerMaintainsCoverageAndReleaseInvariants() {
        var rng = TestRNG(seed: 0xBA4D_1001)
        let context = DisplayContext(appearance: .testAppearance)
        let key = LayoutKey(contentVersion: 0, width: 420, themeVersion: context.themeVersion)
        let item = TestTextItem(
            id: "f", text: String(repeating: "Band raster invariant line.\n", count: 160))
        let entry = PreparedEntry(
            itemID: "f", key: key,
            content: item.prepare(
                for: DisplaySizeConstraint(width: 420), context: context, previous: nil))
        let layer = DisplayItemLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 420, height: entry.height)
        layer.show(itemID: "f", entry: entry, appearance: .testAppearance, scale: 2)

        for _ in 0..<(20 * fuzzScale) {
            let maxY = max(1, Int(entry.height) - 300)
            let y = CGFloat(rng.int(in: 0..<maxY))
            let visible = CGRect(x: 0, y: y, width: 420, height: 300)
            layer.drawBands(in: visible, visible: visible)
            let bands = (layer.sublayers ?? []).compactMap { $0 as? DisplayBandLayer }
            for band in bands where band.frame.intersects(visible) {
                #expect(band.isCurrent)
                #expect(band.contents != nil)
            }
            let keep = visible.insetBy(dx: 0, dy: -200)
            layer.releaseBands(outside: keep)
            for band in bands where !band.frame.intersects(keep) {
                #expect(band.contents == nil)
            }
        }
    }
}

/// Where the characters that show nothing at the end of a line start.
private func visibleEnd(in units: [UInt16], from start: Int, to end: Int) -> Int {
    units[start..<end].lastIndex { !FontTable.isInvisibleAtLineEnd($0) }.map { $0 + 1 } ?? start
}
