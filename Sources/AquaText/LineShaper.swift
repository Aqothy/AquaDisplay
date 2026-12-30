import CoreGraphics
import CoreText
import Foundation
import Synchronization

/// Shapes lines of a layout as Core Text sets them.
///
/// Where text runs in both directions, the order of a line's text also depends on the text around it, as numbers and
/// punctuation take their direction from the letters beside them. So such lines are cut from their paragraph. It stays
/// shaped for the widths to come, which change where its lines end and not the glyphs between. Text that Core Text shaped
/// to measure it stays too, so that it isn't shaped again when it is drawn.
struct LineShaper {
    /// How many characters stay shaped. More than a window shows, and at most 10 MB.
    private static let idleLength = 32_768

    // Core Text allows one thread at a time to use a typesetter and the lines cut from it. So a paragraph is taken out of
    // `idle` while it is in use, and who draws another part of it meanwhile shapes one of their own.
    private struct Paragraph: @unchecked Sendable {
        let preparedID: UInt64
        let range: Range<Int>
        let direction: CTWritingDirection?
        let includesStyleIndex: Bool
        /// Of its runs, as the app can give others for the same text. Without them, it is drawn in the fill color.
        let colors: [CGColor?]?
        let typesetter: CTTypesetter
    }
    private struct Idle {
        /// Those used last are at the end.
        var paragraphs: [Paragraph] = []
        var length = 0
    }
    private static let idle = Mutex(Idle())

    private let prepared: PreparedText
    private let layoutWidth: CGFloat
    private let colors: (any TextColorResolving)?
    private var used: [Paragraph] = []

    /// Call ``finish()`` once the lines are drawn.
    init(_ layout: TextLayout, colors: (any TextColorResolving)? = nil) {
        prepared = layout.prepared
        layoutWidth = layout.availableWidth
        self.colors = colors
    }

    func finish() { Self.keep(used) }

    private static func keep(_ paragraphs: [Paragraph]) {
        guard !paragraphs.isEmpty else { return }
        idle.withLock { idle in
            idle.paragraphs += paragraphs
            idle.length += paragraphs.reduce(0) { $0 + $1.range.count }
            guard idle.length > idleLength else { return }
            // Half of them at once, as each time moves all that stay.
            var dropped = 0
            while idle.length > idleLength / 2, dropped < idle.paragraphs.count - paragraphs.count {
                idle.length -= idle.paragraphs[dropped].range.count
                dropped += 1
            }
            idle.paragraphs.removeFirst(dropped)
        }
    }

    /// Keeps the text in `range`, which was shaped to measure it.
    static func keep(_ typesetter: CTTypesetter, of range: Range<Int>, _ direction: CTWritingDirection?, preparedID: UInt64) {
        keep([
            Paragraph(
                preparedID: preparedID, range: range, direction: direction, includesStyleIndex: false, colors: nil,
                typesetter: typesetter)
        ])
    }

    /// `line`, whose indices count from `origin` in the text.
    ///
    /// For its carets, leave the line break out: left of a number that ends a right-to-left line, Core Text gives the
    /// break half of the first digit.
    mutating func shape(
        _ line: TextLine, includeStyleIndex: Bool, includeLineBreak: Bool = true
    ) -> (line: CTLine, origin: Int) {
        let colors = hasOneColor(line) ? nil : colors
        let hasBiDiUnits =
            prepared.paragraphs.indices.contains(line.paragraphIndex) && prepared.paragraphs[line.paragraphIndex].hasBiDiUnits
        let direction: CTWritingDirection? = hasBiDiUnits ? (line.bidiIsRTL ? .rightToLeft : .leftToRight) : nil
        if line.isTruncated {
            let cut = TextLayoutEngine.truncatedCTLine(
                for: prepared, range: line.range,
                availableWidth: TextLayoutEngine.lineAvailableWidth(for: line, in: prepared, layoutWidth: layoutWidth),
                baseWritingDirection: direction, colors: self.colors, includeStyleIndex: includeStyleIndex)
            return (cut.line, cut.origin)
        }
        var (ctLine, origin): (CTLine, Int)
        if !line.range.isEmpty,
            let paragraph = paragraph(of: line, direction, colors, includeStyleIndex: includeStyleIndex)
        {
            origin = paragraph.range.lowerBound
            let string = prepared.text as NSString
            var end = line.range.upperBound
            while !includeLineBreak, end - 1 > line.range.lowerBound, TextLayoutEngine.endsLine(string.character(at: end - 1)) {
                end -= 1
            }
            ctLine = CTTypesetterCreateLine(
                paragraph.typesetter, CFRange(location: line.range.lowerBound - origin, length: end - line.range.lowerBound))
        } else {
            origin = line.range.lowerBound
            ctLine = CTLineCreateWithAttributedString(slice(line.range, nil, colors, includeStyleIndex: includeStyleIndex))
        }
        if line.isJustified, line.width > 0 {
            ctLine = CTLineCreateJustifiedLine(ctLine, 1.0, Double(line.width)) ?? ctLine
        }
        return (ctLine, origin)
    }

    private func hasOneColor(_ line: TextLine) -> Bool {
        let runs = prepared.runs[StyledRun.firstIndex(endingAfter: line.range.lowerBound, in: prepared.runs)...]
            .prefix { $0.range.lowerBound < line.range.upperBound }
        return runs.dropFirst().allSatisfy { $0.style.color == runs.first?.style.color }
    }

    /// The shaped text that `line` is cut from, or `nil` if the line can be shaped alone and nothing else was.
    private mutating func paragraph(
        of line: TextLine, _ direction: CTWritingDirection?, _ colors: (any TextColorResolving)?, includeStyleIndex: Bool
    ) -> Paragraph? {
        func isOfLine(_ paragraph: Paragraph) -> Bool {
            paragraph.range.contains(line.range) && paragraph.direction == direction
                && paragraph.includesStyleIndex == includeStyleIndex
        }
        // Its colors are the same, as this shaper has only one palette.
        if let last = used.last, isOfLine(last), (last.colors == nil) == (colors == nil) { return last }
        let range = direction == nil ? line.range : Self.paragraph(around: line.range, in: prepared.text as NSString)
        let runColors = colors.map { colors in
            prepared.runs[StyledRun.firstIndex(endingAfter: range.lowerBound, in: prepared.runs)...]
                .prefix { $0.range.lowerBound < range.upperBound }.map { colors.resolve($0.style.color) }
        }
        let idle = Self.idle.withLock { [prepared] idle in
            guard
                let index = idle.paragraphs.lastIndex(where: {
                    $0.preparedID == prepared.cacheID && isOfLine($0) && $0.colors == runColors
                })
            else { return nil as Paragraph? }
            idle.length -= idle.paragraphs[index].range.count
            return idle.paragraphs.remove(at: index)
        }
        guard idle != nil || direction != nil else { return nil }
        let paragraph =
            idle
            ?? Paragraph(
                preparedID: prepared.cacheID, range: range, direction: direction, includesStyleIndex: includeStyleIndex,
                colors: runColors,
                typesetter: CTTypesetterCreateWithAttributedString(
                    slice(range, direction, colors, includeStyleIndex: includeStyleIndex)))
        used.append(paragraph)
        return paragraph
    }

    private func slice(
        _ range: Range<Int>, _ direction: CTWritingDirection?, _ colors: (any TextColorResolving)?, includeStyleIndex: Bool
    ) -> NSAttributedString {
        StyledText.attributedSlice(
            of: prepared.text as NSString, range: range, runs: prepared.runs, colors: colors,
            includeStyleIndex: includeStyleIndex, baseWritingDirection: direction)
    }

    /// The text that decides the order of a line.
    static func paragraph(around line: Range<Int>, in string: NSString) -> Range<Int> {
        func endsParagraph(_ offset: Int) -> Bool {
            TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: offset - 1))
        }
        var (start, end) = (line.lowerBound, line.upperBound)
        while start > 0, !endsParagraph(start) { start -= 1 }
        while end < string.length, end == start || !endsParagraph(end) { end += 1 }
        return start..<end
    }
}
