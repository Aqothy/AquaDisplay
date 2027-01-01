import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

@MainActor
struct TextFormattingAndBridgeTests {
    // MARK: - Packed Layout Invariant

    @Test func textLineRemainsPackedTo64Bytes() {
        #expect(MemoryLayout<TextLine>.stride == 64)
    }

    // MARK: - TextAlignment

    @Test func paragraphAlignmentPositionsLinesCaretsSelectionAndLinksExactly() throws {
        let font = TextTestFonts.body
        let url = try #require(URL(string: "https://example.com/aligned"))
        let width: CGFloat = 320

        for alignment: TextAlignment in [.leading, .center, .trailing] {
            var styled = StyledText()
            let linkIdx = styled.link(url)
            styled.paragraphs = [StyledParagraph(start: 0, firstLineIndent: 20, alignment: alignment)]
            styled.append("Click ", font: font)
            styled.append("here", font: font, style: TextRunStyle(isUnderlined: true, linkIndex: linkIdx))
            let layout = TextLayoutEngine.layout(styled, width: width)
            let line = try #require(layout.lines.first)

            switch alignment {
            case .leading:
                #expect(abs(line.x - 20) < 0.01)
            case .center:
                let expected = 20 + (width - 20 - line.width) / 2
                #expect(abs(line.x - expected) < 0.01)
            case .trailing:
                let expected = width - line.width
                #expect(abs(line.x - expected) < 0.01)
            case .natural:
                break
            }

            let startCaret = try #require(layout.caretRect(for: 0))
            #expect(abs(startCaret.minX - line.x) < 0.5)

            let endCaret = try #require(layout.caretRect(for: styled.length))
            #expect(abs(endCaret.minX - (line.x + line.width)) < 1.0)

            #expect(layout.offset(closestTo: CGPoint(x: line.x + 1, y: line.top + 4)) == 0)
            #expect(
                layout.offset(closestTo: CGPoint(x: line.x + line.width + 5, y: line.top + 4))
                    == styled.length)

            let linkRange = 6..<10
            let linkRect = try #require(layout.selectionRects(for: linkRange).first)
            #expect(linkRect.minX > line.x)
            #expect(linkRect.maxX <= line.x + line.width + 1)
            #expect(layout.link(at: CGPoint(x: linkRect.midX, y: linkRect.midY)) == url)
            #expect(layout.link(at: CGPoint(x: max(0, line.x - 4), y: linkRect.midY)) == nil)
        }
    }

    /// However many they are.
    @Test func everySelectedLineIsHighlightedAsWideAsItIs() {
        let text = (0..<2_000).map { String(repeating: "x", count: $0 % 7) }.joined(separator: "\n")
        let layout = TextLayoutEngine.layout(StyledText(text, font: TextTestFonts.code), width: 400)
        let rects = layout.selectionRects(for: 0..<text.utf16.count)
        #expect(rects.count == 1_999 || rects.count == 2_000)
        for (line, rect) in zip(layout.lines, rects.dropLast()) {
            #expect(rect.minY == line.top && rect.width == line.width + line.height / 3)
        }
    }

    /// Where a line is full at a space, Core Text's typesetter leaves a no-break space after that on it. Apple's text views
    /// start the next line with it, as a word's first character.
    @Test func noBreakSpacesStartALineAsInATextView() throws {
        for text in ["word a \u{A0}bcd e", "longer word \u{A0}b", "a word \u{202F}more a", "a longer \u{A0}\u{A0}bcd"] {
            let styled = StyledText(text, font: TextTestFonts.body)
            let prepared = PreparedText(styled)
            for width in stride(from: CGFloat(60), to: 130, by: 0.5) {
                let (content, manager) = (NSTextContentStorage(), NSTextLayoutManager())
                let container = NSTextContainer(size: CGSize(width: width, height: 10_000))
                container.lineFragmentPadding = 0
                manager.textContainer = container
                content.addTextLayoutManager(manager)
                content.attributedString = StyledText.attributedSlice(
                    of: text as NSString, range: 0..<text.utf16.count, runs: styled.runs)
                var lines: [Range<Int>] = []
                manager.enumerateTextLayoutFragments(from: nil, options: .ensuresLayout) { fragment in
                    lines += fragment.textLineFragments.compactMap { Range($0.characterRange) }
                    return true
                }
                #expect(prepared.fit(width: width).lines.map(\.range) == lines, "\(text.debugDescription) at \(width)")
            }
        }
        // A no-break space followed by a regular space isn't glued to a word, so Core Text's break stays.
        let text = "แน่นอน\t한국어 👨‍👩‍👧\u{2068}bar\u{2069} of foo\u{2060}bar بالعالم שלום \u{A0} กู้"
        let styled = StyledText(text, font: TextTestFonts.body)
        let typesetter = CTTypesetterCreateWithAttributedString(
            StyledText.attributedSlice(
                of: text as NSString, range: 0..<styled.length, runs: styled.runs, baseWritingDirection: .rightToLeft))
        let count = CTTypesetterSuggestLineBreak(typesetter, 0, 289)
        #expect(PreparedText(styled).fit(width: 289).lines.first?.range == 0..<count)
    }
}
