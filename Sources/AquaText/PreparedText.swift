public import CoreGraphics
import CoreText
public import Foundation
import Synchronization

/// A foreground color override for a UTF-16 range inside monospaced code text.
///
/// Pass sorted, non-overlapping spans to
/// ``PreparedText/init(code:font:lineHeight:tabInterval:colorSpans:defaultColor:previous:)`` for syntax
/// highlighting without building a full ``StyledText``.
public struct TextColorSpan: Equatable, Sendable {
    public let range: Range<Int>
    public let color: TextColor

    public init(range: Range<Int>, color: TextColor) {
        self.range = range
        self.color = color
    }
}

/// Text ready to be laid out at any width.
///
/// Create it once off the main thread, then call ``fit(width:)`` for each width.
///
/// `PreparedText` stores unresolved ``TextColor`` values so the same instance stays valid across
/// Light and Dark appearance changes.
public final class PreparedText: Sendable {
    private static let nextCacheID = Atomic<UInt64>(1)

    /// One paragraph of a ``PreparedText``.
    public struct Paragraph: Sendable {
        public let styled: StyledParagraph
        /// UTF-16 range of this paragraph in ``PreparedText/text``.
        public let range: Range<Int>
        let hasInlineDecorations: Bool
        /// The most that a background in it reaches out of its text.
        let backgroundInsets: CGSize
        let hasBiDiUnits: Bool
    }

    /// Lines at `width`, and the most that any of them has of `overhang`.
    private struct FittedLines {
        let width: CGFloat
        let lines: [TextLine]
        let overhang: GlyphOverhang
    }

    let cacheID = PreparedText.nextCacheID.wrappingAdd(1, ordering: .relaxed).oldValue
    public let text: String
    /// Finds characters by their offset at once. Swift's own strings go through the text for that if any isn't ASCII.
    var string: NSString { foundationText as NSString }
    private let foundationText: String
    /// UTF-16 code unit length of ``text``.
    public let length: Int
    public let runs: [StyledRun]
    public let links: [URL]
    public let options: TextLayoutOptions
    public let paragraphs: [Paragraph]
    /// Approximate heap memory retained by this prepared text, in bytes.
    public let retainedBytes: Int
    /// Those of the text before it changed, up to the change.
    private let settled: FittedLines?
    private let lastFit = Mutex<FittedLines?>(nil)

    public static let empty = PreparedText(StyledText(), options: TextLayoutOptions())

    /// Prepares `styled` for any width.
    ///
    /// Pass the prior `PreparedText` as `previous` during streaming updates. At the same width, only the text from the
    /// first line that changed is then laid out again.
    ///
    /// - Parameters:
    ///   - styled: The attributed text to lay out.
    ///   - options: Wrapping, line spacing, line limit, and truncation options.
    ///   - previous: The text before it changed.
    public init(
        _ styled: StyledText, options: TextLayoutOptions = TextLayoutOptions(),
        previous: PreparedText? = nil
    ) {
        text = styled.text
        // Text of ASCII alone is as long in UTF-8.
        let units = styled.text.utf8.count == styled.length ? [] : (styled.text as NSString).units(in: 0..<styled.length)
        foundationText = units.isEmpty ? styled.text : NSString(characters: units, length: units.count) as String
        length = styled.length
        runs = styled.runs
        links = styled.links
        self.options = options

        let starts = styled.paragraphs.isEmpty ? [StyledParagraph(start: 0)] : styled.paragraphs
        var (paragraphs, run) = ([Paragraph](), 0)
        for (index, paragraph) in starts.enumerated() {
            let range = paragraph.start..<max(paragraph.start, index + 1 < starts.count ? starts[index + 1].start : styled.length)
            guard !range.isEmpty else { continue }
            while run < runs.count, runs[run].range.upperBound <= range.lowerBound { run += 1 }
            let own = runs[run...].prefix { $0.range.lowerBound < range.upperBound }
            let hasInlineDecorations = own.contains { run in
                let style = run.style
                return style.backgroundColor != nil || style.isUnderlined || style.isStruck || style.linkIndex != nil
                    || style.attachment != nil
            }
            let insets = own.lazy.filter { $0.style.backgroundColor != nil }.map(\.style.backgroundInsets)
            paragraphs.append(
                Paragraph(
                    styled: paragraph, range: range, hasInlineDecorations: hasInlineDecorations,
                    backgroundInsets: CGSize(
                        width: insets.map(\.horizontal).max() ?? 0, height: insets.map(\.vertical).max() ?? 0),
                    hasBiDiUnits: !units.isEmpty && units[range].contains(where: TextLayoutEngine.isBiDiCodeUnit)))
        }
        self.paragraphs = paragraphs
        retainedBytes =
            256 + styled.text.utf8.count + units.count * MemoryLayout<UInt16>.stride + styled.runs.capacity * MemoryLayout<StyledRun>.stride
            + paragraphs.capacity * MemoryLayout<Paragraph>.stride
        settled = previous.flatMap { $0.settledLines(in: styled, paragraphs, options) }
    }

    /// The lines of this text that `styled` begins with.
    private func settledLines(in styled: StyledText, _ paragraphs: [Paragraph], _ options: TextLayoutOptions) -> FittedLines? {
        guard options == self.options, let last = lastFit.withLock({ $0 }) else { return nil }
        let changed = TextDiff.firstDifferingUTF16((text, runs), (styled.text, styled.runs))
        let same = zip(self.paragraphs, paragraphs).prefix { $0.styled == $1.styled }.count
        let end = min(changed, [self.paragraphs, paragraphs].compactMap { $0.dropFirst(same).first?.range.lowerBound }.min() ?? .max)
        // A line's direction can depend on all text up to the next paragraph separator, and a line feed that arrives
        // belongs to the return before it. The last line that the options allow is cut if text arrives.
        let count = last.lines.prefix(options.maximumNumberOfLines > 0 ? options.maximumNumberOfLines - 1 : .max).lastIndex {
            $0.range.upperBound < end && !$0.range.isEmpty
                && TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: $0.range.upperBound - 1))
        }
        guard let count else { return nil }
        return FittedLines(width: last.width, lines: Array(last.lines[...count]), overhang: last.overhang)
    }

    /// Measures source code, whose lines don't wrap.
    ///
    /// - Parameters:
    ///   - code: The raw source code string.
    ///   - font: Monospaced font applied to all lines.
    ///   - lineHeight: Fixed line height in points, or `nil` to use `font.lineHeight`.
    ///   - tabInterval: Regular tab stop spacing in points, or `0` to advance one character width.
    ///   - colorSpans: Optional sorted, non-overlapping syntax-highlighting color spans in UTF-16
    ///     offsets. Out-of-order or overlapping spans are skipped.
    ///   - defaultColor: Color applied to ranges not covered by `colorSpans`.
    ///   - previous: The code before it changed, to measure only from the first line that differs.
    public convenience init(
        code: String, font: TextFont, lineHeight: CGFloat? = nil, tabInterval: CGFloat = 0,
        colorSpans: [TextColorSpan] = [], defaultColor: TextColor = .primary, previous: PreparedText? = nil
    ) {
        let characterWidth = FontTable.table(for: font).letterWidths[0x30]
        self.init(
            StyledText(
                code: code, font: font, tabInterval: tabInterval > 0 ? tabInterval : max(1, characterWidth),
                colorSpans: colorSpans, defaultColor: defaultColor),
            options: TextLayoutOptions(wraps: false, fixedLineHeight: lineHeight ?? font.lineHeight), previous: previous)
    }

    /// Wraps this prepared text to `width`, which `.greatestFiniteMagnitude` or `.infinity` leaves unlimited.
    public func fit(width: CGFloat) -> TextLayout {
        guard length > 0 else { return .empty }
        let settled = settled?.width == width ? settled : nil
        var breaker = LineBreaker(self, width: width, after: settled?.lines ?? [], overhang: settled?.overhang ?? GlyphOverhang())
        breaker.addLines()
        let lines = breaker.lines
        lastFit.withLock { $0 = FittedLines(width: width, lines: lines, overhang: breaker.overhang) }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(width: ceil(lines.lazy.map { $0.x + $0.width }.max() ?? 0), height: ceil(lines.last?.bottom ?? 0)),
            minX: lines.lazy.map(\.x).min() ?? 0, lines: lines, isTruncated: breaker.isTruncated,
            overhang: breaker.overhang)
    }
}
