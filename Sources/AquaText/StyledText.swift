public import CoreGraphics
public import CoreText
public import Foundation
import Synchronization

/// A contiguous UTF-16 range inside a ``StyledText`` sharing one font, style, and tab interval.
public struct StyledRun: Equatable, Sendable {
    /// UTF-16 code unit range in ``StyledText/text``.
    public var range: Range<Int>
    public var font: TextFont
    public var style: TextRunStyle
    /// Regular tab stop spacing in points, or `0` to use Core Text's default tab stops.
    public var tabInterval: CGFloat

    public init(range: Range<Int>, font: TextFont, style: TextRunStyle, tabInterval: CGFloat = 0) {
        self.range = range
        self.font = font
        self.style = style
        self.tabInterval = tabInterval
    }

    public static func == (lhs: StyledRun, rhs: StyledRun) -> Bool {
        lhs.range == rhs.range && lhs.style == rhs.style && lhs.tabInterval == rhs.tabInterval
            && lhs.font == rhs.font
    }

    /// The first of `runs` that ends after `offset`, or their count.
    static func firstIndex(endingAfter offset: Int, in runs: [StyledRun]) -> Int {
        runs.indices.partitionPoint { runs[$0].range.upperBound > offset }
    }
}

extension Range<Int> {
    /// The first for which `isPast` is true, as it is for all after that, or the upper bound.
    @inline(__always)
    package func partitionPoint(_ isPast: (Int) -> Bool) -> Int {
        var (low, high) = (lowerBound, upperBound)
        while low < high {
            let middle = (low + high) / 2
            if isPast(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

/// An attributed text model built for fast off-main measurement with ``PreparedText``.
///
/// Stores plain UTF-16 text alongside flat arrays of ``StyledRun`` values, ``StyledParagraph``
/// descriptors, and deduplicated link URLs. Colors remain semantic tokens until draw time so the
/// same `StyledText` and ``PreparedText`` work in both Light and Dark appearances.
public struct StyledText: Equatable, Sendable {
    /// The attribute with the index of the run that a character is in.
    static let styleKey = NSAttributedString.Key("AquaTextStyleIndex")

    public private(set) var text = ""
    /// Total UTF-16 code unit count of ``text``.
    public private(set) var length = 0
    public private(set) var runs: [StyledRun] = []
    /// Optional paragraph descriptors ordered by ascending ``StyledParagraph/start``.
    ///
    /// When empty, the entire text is laid out as a single default paragraph starting at offset `0`.
    public var paragraphs: [StyledParagraph] = []
    /// Deduplicated link destinations referenced by ``TextRunStyle/linkIndex``.
    public private(set) var links: [URL] = []
    private var linkIndices: [URL: Int] = [:]

    public static func == (lhs: StyledText, rhs: StyledText) -> Bool {
        lhs.text == rhs.text && lhs.runs == rhs.runs && lhs.paragraphs == rhs.paragraphs
            && lhs.links == rhs.links
    }

    /// Creates an empty styled text, optionally pre-populating its link table so link indices stay
    /// consistent across split chunks of one document.
    public init(existingLinks: [URL] = []) {
        guard !existingLinks.isEmpty else { return }
        links = existingLinks
        linkIndices.reserveCapacity(existingLinks.count)
        for (index, url) in existingLinks.enumerated() where linkIndices[url] == nil {
            linkIndices[url] = index
        }
    }

    public init(
        _ string: String,
        font: TextFont,
        style: TextRunStyle = TextRunStyle(),
        alignment: TextAlignment = .natural
    ) {
        guard !string.isEmpty else { return }
        if alignment != .natural {
            paragraphs = [StyledParagraph(start: 0, alignment: alignment)]
        }
        append(string, font: font, style: style)
    }

    /// The text of `prepared` up to `end`, and "…" in the style before it.
    init(_ prepared: PreparedText, cutAt end: Int) {
        self.init(existingLinks: prepared.links)
        (text, length) = (prepared.string.substring(to: end), end)
        runs = prepared.runs.prefix { $0.range.lowerBound < end }
        if let last = runs.indices.last { runs[last].range = runs[last].range.lowerBound..<end }
        // A paragraph that starts at `end` has "…" only if that is on a line of its own.
        let isNewLine = end == 0 || TextLayoutEngine.endsLine(prepared.string.character(at: end - 1))
        paragraphs = prepared.paragraphs.map(\.styled).filter { $0.start < end || $0.start == end && isNewLine }
        guard var last = runs.last ?? prepared.runs.first else { return }
        last.style.attachment = nil
        append("…", font: last.font, style: last.style)
    }

    init(code: String, font: TextFont, tabInterval: CGFloat, colorSpans: [TextColorSpan], defaultColor: TextColor) {
        text = code
        length = code.utf16.count
        var end = 0
        func append(to next: Int, _ color: TextColor) {
            guard next > end else { return }
            runs.append(StyledRun(range: end..<next, font: font, style: TextRunStyle(color: color), tabInterval: tabInterval))
            end = next
        }
        for span in colorSpans where span.range.lowerBound >= end && span.range.upperBound <= length {
            append(to: span.range.lowerBound, defaultColor)
            append(to: span.range.upperBound, span.color)
        }
        append(to: length, defaultColor)
    }

    /// Appends `string`, coalescing into the trailing run when font, style, and tab interval match.
    public mutating func append(
        _ string: String, font: TextFont, style: TextRunStyle = TextRunStyle(),
        tabInterval: CGFloat = 0
    ) {
        guard !string.isEmpty else { return }
        let start = length
        let count = string.utf16.count
        text += string
        length += count
        if let lastIndex = runs.indices.last,
            runs[lastIndex].range.upperBound == start,
            runs[lastIndex].style == style,
            runs[lastIndex].tabInterval == tabInterval,
            runs[lastIndex].font == font
        {
            runs[lastIndex].range = runs[lastIndex].range.lowerBound..<length
        } else {
            runs.append(
                StyledRun(range: start..<length, font: font, style: style, tabInterval: tabInterval)
            )
        }
    }

    /// Appends `attachment`, as one character in a run of its own. A line with nothing else is as high as it is.
    public mutating func append(_ attachment: TextAttachment, font: TextFont, style: TextRunStyle = TextRunStyle()) {
        var style = style
        style.attachment = attachment
        text += TextAttachment.character
        runs.append(StyledRun(range: length..<(length + 1), font: font, style: style, tabInterval: 0))
        length += 1
    }

    /// The text in `range` (UTF-16), or all of it, with what each attachment stands for in its place.
    public func plainText(in range: Range<Int>? = nil) -> String {
        let range = range ?? 0..<length
        if range.count == length, !runs.contains(where: { $0.style.attachment != nil }) { return text }
        let plain = NSMutableString(string: (text as NSString).substring(with: NSRange(range)))
        for run in runs.reversed() where range.contains(run.range.lowerBound) {
            guard let attachment = run.style.attachment else { continue }
            plain.replaceCharacters(in: NSRange(location: run.range.lowerBound - range.lowerBound, length: 1), with: attachment.text)
        }
        return plain as String
    }

    /// Sets ``StyledRun/tabInterval`` on every run completely contained within `range` (UTF-16).
    public mutating func setTabInterval(_ interval: CGFloat, in range: NSRange) {
        guard range.length > 0, !runs.isEmpty else { return }
        let lo = range.location
        let hi = NSMaxRange(range)
        var low = 0
        var high = runs.count
        while low < high {
            let mid = (low + high) >> 1
            if runs[mid].range.lowerBound < lo { low = mid + 1 } else { high = mid }
        }
        var index = low
        while index < runs.count, runs[index].range.lowerBound < hi {
            if runs[index].range.upperBound <= hi { runs[index].tabInterval = interval }
            index += 1
        }
    }

    /// Registers `url` in ``links`` (deduplicating repeated URLs) and returns its index for use in
    /// ``TextRunStyle/linkIndex``.
    public mutating func link(_ url: URL) -> Int {
        if let existing = linkIndices[url] { return existing }
        let index = links.count
        links.append(url)
        linkIndices[url] = index
        return index
    }

    /// The text in `range` (UTF-16) of `text` for Core Text, which draws it in the fill color of the context.
    ///
    /// `runs` are those of all of `text`. Without a `baseWritingDirection`, that is the one of the first letter.
    public static func attributedSlice(
        of text: NSString, range: Range<Int>, runs: [StyledRun], baseWritingDirection: CTWritingDirection? = nil
    ) -> NSAttributedString {
        let slice = NSMutableAttributedString(string: text.substring(with: NSRange(range)))
        slice.beginEditing()
        var index = StyledRun.firstIndex(endingAfter: range.lowerBound, in: runs)
        while index < runs.count, runs[index].range.lowerBound < range.upperBound {
            let run = runs[index]
            var attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): run.font.font,
                .init(kCTForegroundColorFromContextAttributeName as String): true, styleKey: index,
            ]
            if let room = run.style.attachment?.runDelegate { attributes[.init(kCTRunDelegateAttributeName as String)] = room }
            if run.tabInterval > 0 || baseWritingDirection != nil {
                attributes[.init(kCTParagraphStyleAttributeName as String)] =
                    paragraphStyle(tabInterval: run.tabInterval, baseWritingDirection: baseWritingDirection ?? .natural)
            }
            let own = run.range.clamped(to: range)
            slice.setAttributes(attributes, range: NSRange(location: own.lowerBound - range.lowerBound, length: own.count))
            index += 1
        }
        slice.endEditing()
        return slice
    }

    private static func paragraphStyle(tabInterval: CGFloat, baseWritingDirection: CTWritingDirection) -> CTParagraphStyle {
        withUnsafePointer(to: baseWritingDirection) { direction in
            withUnsafePointer(to: tabInterval) { interval in
                withUnsafePointer(to: [] as CFArray) { stops in
                    var settings = [
                        CTParagraphStyleSetting(
                            spec: .baseWritingDirection, valueSize: MemoryLayout<CTWritingDirection>.size, value: direction)
                    ]
                    if tabInterval > 0 {
                        settings += [
                            CTParagraphStyleSetting(spec: .tabStops, valueSize: MemoryLayout<CFArray>.size, value: stops),
                            CTParagraphStyleSetting(spec: .defaultTabInterval, valueSize: MemoryLayout<CGFloat>.size, value: interval),
                        ]
                    }
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }
    }
}

extension StyledText {
    /// About how many UTF-16 units fill a line, from what fills the first one in the widths of the first font. A letter
    /// that isn't ASCII counts as an "o", or as a square from three bytes of UTF-8 on, as most are Chinese, Japanese,
    /// Korean, or emoji.
    package func lineLength(width: CGFloat) -> Int {
        guard let font = runs.first?.font else { return 1 }
        let widths = FontTable.table(for: font).letterWidths
        let (letter, square) = (widths[Int(UInt8(ascii: "o"))], font.pointSize)
        var (left, length) = (width, 0)
        for byte in text.utf8 {
            switch byte {
            case 0..<0x80: left -= widths[Int(byte)]
            case 0x80..<0xC0: continue  // The rest of a letter that was counted at its first byte.
            case 0xC0..<0xE0: left -= letter
            default: left -= square
            }
            if left < 0 { break }
            length += byte < 0xF0 ? 1 : 2
        }
        return max(1, length)
    }
}
