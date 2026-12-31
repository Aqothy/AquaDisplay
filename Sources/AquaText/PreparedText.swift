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
        length = styled.length
        runs = styled.runs
        links = styled.links
        self.options = options

        let prefix = previous.map { TextDiff.commonPrefix($0.text, styled.text, knownLength: $0.length) }
        let isASCII = styled.text.utf8.count == styled.length
        let sharedUTF16 = prefix.map { $0?.utf16 ?? styled.length } ?? 0
        let buffer = isASCII
            ? nil
            : Self.makeUTF16Buffer(from: styled.text, length: styled.length, previous: previous, prefix: prefix)

        let starts = styled.paragraphs.isEmpty ? [StyledParagraph(start: 0)] : styled.paragraphs
        var (paragraphs, run, prevIndex) = ([Paragraph](), 0, 0)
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
            let hasBiDiUnits = buffer.map {
                Self.paragraphHasBiDi(in: range, buffer: $0, previous: previous, prevIndex: &prevIndex, sharedUTF16: sharedUTF16)
            } ?? false
            paragraphs.append(
                Paragraph(
                    styled: paragraph, range: range, hasInlineDecorations: hasInlineDecorations,
                    backgroundInsets: CGSize(
                        width: insets.map(\.horizontal).max() ?? 0, height: insets.map(\.vertical).max() ?? 0),
                    hasBiDiUnits: hasBiDiUnits))
        }
        if let buffer, let base = buffer.baseAddress {
            foundationText = NSString(charactersNoCopy: base, length: buffer.count, freeWhenDone: true) as String
        } else {
            foundationText = styled.text
        }
        self.paragraphs = paragraphs
        retainedBytes =
            256 + styled.text.utf8.count + (isASCII ? 0 : styled.length * MemoryLayout<UInt16>.stride)
            + styled.runs.capacity * MemoryLayout<StyledRun>.stride
            + paragraphs.capacity * MemoryLayout<Paragraph>.stride
        settled = previous.flatMap {
            $0.settledLines(in: styled, paragraphs, options, textDiff: prefix.flatMap { $0?.utf16 } ?? .max)
        }
    }

    private static func makeUTF16Buffer(
        from text: String, length: Int, previous: PreparedText?, prefix: (utf8: Int, utf16: Int)??
    ) -> UnsafeMutableBufferPointer<UInt16>? {
        guard length > 0, let raw = malloc(length * MemoryLayout<UInt16>.stride) else { return nil }
        let ptr = raw.bindMemory(to: UInt16.self, capacity: length)
        let (sharedUTF8, sharedUTF16) = prefix.map { $0 ?? (text.utf8.count, length) } ?? (0, 0)
        if let previous, sharedUTF16 > 0 {
            CFStringGetCharacters(previous.string, CFRange(location: 0, length: sharedUTF16), ptr)
            if sharedUTF16 < length {
                let tailStart = text.utf8.index(text.startIndex, offsetBy: sharedUTF8)
                let tailLength = length - sharedUTF16
                if tailLength > 256 {
                    (String(text[tailStart...]) as NSString).getCharacters(
                        ptr + sharedUTF16, range: NSRange(location: 0, length: tailLength))
                } else {
                    var i = sharedUTF16
                    for unit in text[tailStart...].utf16 {
                        ptr[i] = unit
                        i += 1
                    }
                }
            }
        } else {
            (text as NSString).getCharacters(ptr, range: NSRange(location: 0, length: length))
        }
        return UnsafeMutableBufferPointer(start: ptr, count: length)
    }

    private static func paragraphHasBiDi(
        in range: Range<Int>, buffer: UnsafeMutableBufferPointer<UInt16>, previous: PreparedText?,
        prevIndex: inout Int, sharedUTF16: Int
    ) -> Bool {
        if let previous, sharedUTF16 > range.lowerBound {
            let prev = previous.paragraphs
            while prevIndex < prev.count, prev[prevIndex].range.upperBound <= range.lowerBound { prevIndex += 1 }
            let sharedEnd = min(range.upperBound, sharedUTF16)
            if prevIndex < prev.count, prev[prevIndex].range.lowerBound <= range.lowerBound,
                prev[prevIndex].range.upperBound >= sharedEnd
            {
                if !prev[prevIndex].hasBiDiUnits {
                    return sharedEnd < range.upperBound
                        && buffer[sharedEnd..<range.upperBound].contains(where: TextLayoutEngine.isBiDiCodeUnit)
                }
                if prev[prevIndex].range == range, sharedEnd == range.upperBound { return true }
            }
        }
        return buffer[range].contains(where: TextLayoutEngine.isBiDiCodeUnit)
    }

    /// The lines of this text that `styled` begins with.
    private func settledLines(
        in styled: StyledText, _ paragraphs: [Paragraph], _ options: TextLayoutOptions, textDiff: Int
    ) -> FittedLines? {
        guard options == self.options, let last = lastFit.withLock({ $0 }) else { return nil }
        let changed = min(textDiff, TextDiff.firstDifferingRun(runs, styled.runs))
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
