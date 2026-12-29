import CoreGraphics
import CoreText
import Foundation
import Synchronization

/// Shapes lines of a layout as Core Text sets them.
///
/// Where text runs in both directions, the order of a line's text also depends on the text around it, as numbers and
/// punctuation take their direction from the letters beside them. So such lines are cut from their paragraph. It stays
/// shaped for the widths to come, which change where its lines end and not the glyphs between.
struct LineShaper {
    /// How many characters stay shaped. More than a window shows, and at most 10 MB.
    private static let idleLength = 32_768

    // Core Text allows one thread at a time to use a typesetter and the lines cut from it. So a paragraph is taken out of
    // `idle` while it is in use, and who draws another part of it meanwhile shapes one of their own.
    private struct Paragraph: @unchecked Sendable {
        let preparedID: UInt64
        let range: Range<Int>
        let includesStyleIndex: Bool
        /// Of its runs, as the app can give others for the same text.
        let colors: [CGColor?]?
        let typesetter: CTTypesetter
    }
    private static let idle = Mutex<[Paragraph]>([])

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

    func finish() {
        guard !used.isEmpty else { return }
        Self.idle.withLock { idle in
            idle += used
            var length = idle.reduce(0) { $0 + $1.range.count }
            while length > Self.idleLength, idle.count > used.count { length -= idle.removeFirst().range.count }
        }
    }

    /// `line`, whose indices count from `origin` in the text.
    ///
    /// For its carets, leave the line break out: left of a number that ends a right-to-left line, Core Text gives the
    /// break half of the first digit.
    mutating func shape(
        _ line: TextLine, includeStyleIndex: Bool, includeLineBreak: Bool = true
    ) -> (line: CTLine, origin: Int) {
        let hasBiDiUnits =
            prepared.paragraphs.indices.contains(line.paragraphIndex) && prepared.paragraphs[line.paragraphIndex].hasBiDiUnits
        let direction: CTWritingDirection? = hasBiDiUnits ? (line.bidiIsRTL ? .rightToLeft : .leftToRight) : nil
        if line.isTruncated {
            let cut = TextLayoutEngine.truncatedCTLine(
                for: prepared, range: line.range,
                availableWidth: TextLayoutEngine.lineAvailableWidth(for: line, in: prepared, layoutWidth: layoutWidth),
                baseWritingDirection: direction, colors: colors, includeStyleIndex: includeStyleIndex)
            return (cut.line, cut.origin)
        }
        var (ctLine, origin): (CTLine, Int)
        if let direction, !line.range.isEmpty {
            let paragraph = paragraph(of: line, direction, includeStyleIndex: includeStyleIndex)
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
            ctLine = CTLineCreateWithAttributedString(slice(line.range, nil, includeStyleIndex: includeStyleIndex))
        }
        if line.isJustified, line.width > 0 {
            ctLine = CTLineCreateJustifiedLine(ctLine, 1.0, Double(line.width)) ?? ctLine
        }
        return (ctLine, origin)
    }

    private mutating func paragraph(
        of line: TextLine, _ direction: CTWritingDirection, includeStyleIndex: Bool
    ) -> Paragraph {
        func isOfLine(_ paragraph: Paragraph) -> Bool {
            paragraph.range.contains(line.range) && paragraph.includesStyleIndex == includeStyleIndex
        }
        if let last = used.last, isOfLine(last) { return last }
        let range = Self.paragraph(around: line.range, in: prepared.text as NSString)
        let colors = colors.map { colors in
            prepared.runs[StyledRun.firstIndex(endingAfter: range.lowerBound, in: prepared.runs)...]
                .prefix { $0.range.lowerBound < range.upperBound }.map { colors.resolve($0.style.color) }
        }
        let idle = Self.idle.withLock { [prepared] idle in
            idle.lastIndex { $0.preparedID == prepared.cacheID && isOfLine($0) && $0.colors == colors }
                .map { idle.remove(at: $0) }
        }
        let paragraph =
            idle
            ?? Paragraph(
                preparedID: prepared.cacheID, range: range, includesStyleIndex: includeStyleIndex, colors: colors,
                typesetter: CTTypesetterCreateWithAttributedString(slice(range, direction, includeStyleIndex: includeStyleIndex)))
        used.append(paragraph)
        return paragraph
    }

    private func slice(
        _ range: Range<Int>, _ direction: CTWritingDirection?, includeStyleIndex: Bool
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
