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
        var low = 0
        var high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if runs[mid].range.upperBound <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The characters of a text from `start`, `count` long, that can be kerned with one of run `index`.
    static func kerningRange(ofRunAt index: Int, in runs: [StyledRun], from start: Int, count: Int, table: FontWidthTable) -> Range<Int> {
        guard table.hasASCIIKerning else { return 0..<0 }
        let range = kerningRange(ofRunAt: index, in: runs).clamped(to: start..<(start + count))
        return (range.lowerBound - start)..<(range.upperBound - start)
    }

    /// The characters that can be kerned with one of run `index`: its own, and the nearest of the runs
    /// beside it that are shaped alike, as when only the color changes.
    static func kerningRange(ofRunAt index: Int, in runs: [StyledRun]) -> Range<Int> {
        let run = runs[index]
        func reach(_ other: Int) -> Int {
            guard runs.indices.contains(other) else { return 0 }
            let (style, font) = (runs[other].style, runs[other].font)
            return style.tracking == run.style.tracking && style.baselineOffset == run.style.baselineOffset
                && font == run.font ? 1 : 0
        }
        return (run.range.lowerBound - reach(index - 1))..<(run.range.upperBound + reach(index + 1))
    }
}

/// An attributed text model built for fast off-main measurement with ``PreparedText``.
///
/// Stores plain UTF-16 text alongside flat arrays of ``StyledRun`` values, ``StyledParagraph``
/// descriptors, and deduplicated link URLs. Colors remain semantic tokens until draw time so the
/// same `StyledText` and ``PreparedText`` work in both Light and Dark appearances.
public struct StyledText: Equatable, Sendable {
    /// Attribute key storing the originating run index (`NSNumber`) when
    /// ``attributedSlice(of:range:runs:colors:includeStyleIndex:baseWritingDirection:)`` is called
    /// with `includeStyleIndex: true`.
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

    private static let clearColor = CGColor(gray: 0, alpha: 0)

    /// Builds a Core Text `NSAttributedString` for a UTF-16 slice of `text`.
    ///
    /// Used internally to shape individual visible lines on demand and exposed for callers that
    /// build custom Core Text lines from ``StyledRun`` arrays.
    ///
    /// - Parameters:
    ///   - text: The full backing string.
    ///   - range: The UTF-16 slice to extract.
    ///   - runs: Ordered style runs covering `text`.
    ///   - colors: Optional palette used to attach `kCTForegroundColorAttributeName`. Without it, the text is drawn
    ///     in the fill color of the context.
    ///   - includeStyleIndex: When `true`, attaches ``styleKey`` to each run so decorations and
    ///     links can be recovered from the resulting `CTRun`s.
    ///   - baseWritingDirection: Optional explicit Core Text base writing direction for the slice.
    public static func attributedSlice(
        of text: NSString,
        range: Range<Int>,
        runs: [StyledRun],
        colors: (any TextColorResolving)? = nil,
        includeStyleIndex: Bool = false,
        baseWritingDirection: CTWritingDirection? = nil
    ) -> NSAttributedString {
        guard !range.isEmpty else { return NSAttributedString() }
        let len = range.count
        let cfSub = CFStringCreateWithSubstring(
            nil, text as CFString, CFRange(location: range.lowerBound, length: len))
        guard let attributed = CFAttributedStringCreateMutable(nil, len) else {
            return NSAttributedString()
        }
        CFAttributedStringBeginEditing(attributed)
        CFAttributedStringReplaceString(attributed, CFRange(location: 0, length: 0), cfSub)

        let low = StyledRun.firstIndex(endingAfter: range.lowerBound, in: runs)
        guard low < runs.count else {
            CFAttributedStringEndEditing(attributed)
            return attributed as NSAttributedString
        }

        let styleCFKey = Self.styleKey.rawValue as CFString
        var idx = low
        while idx < runs.count, runs[idx].range.lowerBound < range.upperBound {
            let run = runs[idx]
            let segLo = max(run.range.lowerBound, range.lowerBound)
            var segHi = min(run.range.upperBound, range.upperBound)
            let runIndex = idx
            idx += 1
            guard segLo < segHi else { continue }

            // Coalesce adjacent runs with identical effective attributes when per-run style indices aren't needed.
            if !includeStyleIndex {
                let runFont = run.font.font
                let runColor = colors != nil ? run.style.color : .primary
                let runTab = run.tabInterval
                let runTracking = run.style.tracking
                let runBaselineOffset = run.style.baselineOffset
                while idx < runs.count, runs[idx].range.lowerBound == segHi,
                    runs[idx].range.lowerBound < range.upperBound
                {
                    let next = runs[idx]
                    guard run.style.attachment == nil, next.style.attachment == nil, next.tabInterval == runTab,
                        next.style.tracking == runTracking,
                        next.style.baselineOffset == runBaselineOffset,
                        colors == nil || next.style.color == runColor,
                        next.font.font === runFont || CFEqual(next.font.font, runFont)
                    else { break }
                    segHi = min(next.range.upperBound, range.upperBound)
                    idx += 1
                }
            }

            let cfRange = CFRange(location: segLo - range.lowerBound, length: segHi - segLo)
            CFAttributedStringSetAttribute(attributed, cfRange, kCTFontAttributeName, run.font.font)
            if let colors {
                let cgColor = colors.resolve(run.style.color) ?? Self.clearColor
                CFAttributedStringSetAttribute(
                    attributed, cfRange, kCTForegroundColorAttributeName, cgColor)
            } else {
                CFAttributedStringSetAttribute(
                    attributed, cfRange, kCTForegroundColorFromContextAttributeName, kCFBooleanTrue)
            }
            if run.style.tracking != 0 {
                CFAttributedStringSetAttribute(
                    attributed, cfRange, kCTTrackingAttributeName,
                    NSNumber(value: Double(run.style.tracking)))
            }
            if run.style.baselineOffset != 0 {
                CFAttributedStringSetAttribute(
                    attributed, cfRange, kCTBaselineOffsetAttributeName,
                    NSNumber(value: Double(run.style.baselineOffset)))
            }
            if let delegate = run.style.attachment?.runDelegate {
                CFAttributedStringSetAttribute(attributed, cfRange, kCTRunDelegateAttributeName, delegate)
            }
            if includeStyleIndex {
                CFAttributedStringSetAttribute(
                    attributed, cfRange, styleCFKey, NSNumber(value: runIndex))
            }
            if let pStyle = paragraphStyle(
                tabInterval: run.tabInterval, baseWritingDirection: baseWritingDirection)
            {
                CFAttributedStringSetAttribute(
                    attributed, cfRange, kCTParagraphStyleAttributeName, pStyle)
            }
        }
        CFAttributedStringEndEditing(attributed)
        return attributed as NSAttributedString
    }

    private nonisolated(unsafe) static let ltrParagraphStyle: CTParagraphStyle = makeParagraphStyle(
        tabInterval: 0, baseWritingDirection: .leftToRight)
    private nonisolated(unsafe) static let rtlParagraphStyle: CTParagraphStyle = makeParagraphStyle(
        tabInterval: 0, baseWritingDirection: .rightToLeft)

    private struct TabStyleKey: Hashable {
        let intervalBits: UInt64
        let direction: Int8
    }

    private struct CachedParagraphStyle: @unchecked Sendable {
        let style: CTParagraphStyle
    }

    private static let maxCachedTabStyles = 32
    private static let tabStyleCache = Mutex<[TabStyleKey: CachedParagraphStyle]>([:])

    static func paragraphStyle(
        tabInterval: CGFloat, baseWritingDirection: CTWritingDirection?
    ) -> CTParagraphStyle? {
        if tabInterval <= 0 {
            guard let dir = baseWritingDirection else { return nil }
            switch dir {
            case .leftToRight: return ltrParagraphStyle
            case .rightToLeft: return rtlParagraphStyle
            default: return makeParagraphStyle(tabInterval: 0, baseWritingDirection: dir)
            }
        }
        let key = TabStyleKey(
            intervalBits: Double(tabInterval).bitPattern,
            direction: (baseWritingDirection ?? .natural).rawValue)
        if let hit = tabStyleCache.withLock({ $0[key] }) { return hit.style }
        let style = makeParagraphStyle(
            tabInterval: tabInterval, baseWritingDirection: baseWritingDirection)
        tabStyleCache.withLock { cache in
            if cache.count >= maxCachedTabStyles { cache.removeAll(keepingCapacity: true) }
            cache[key] = CachedParagraphStyle(style: style)
        }
        return style
    }

    private static func makeParagraphStyle(
        tabInterval: CGFloat, baseWritingDirection: CTWritingDirection?
    ) -> CTParagraphStyle {
        let stops = [] as CFArray
        let dir = baseWritingDirection ?? .natural
        return withUnsafePointer(to: stops) { stopsPtr in
            withUnsafePointer(to: tabInterval) { intervalPtr in
                withUnsafePointer(to: dir) { dirPtr in
                    var settings: [CTParagraphStyleSetting] = []
                    if tabInterval > 0 {
                        settings.append(
                            CTParagraphStyleSetting(
                                spec: .tabStops, valueSize: MemoryLayout<CFArray>.size,
                                value: stopsPtr))
                        settings.append(
                            CTParagraphStyleSetting(
                                spec: .defaultTabInterval, valueSize: MemoryLayout<CGFloat>.size,
                                value: intervalPtr))
                    }
                    if baseWritingDirection != nil {
                        settings.append(
                            CTParagraphStyleSetting(
                                spec: .baseWritingDirection,
                                valueSize: MemoryLayout<CTWritingDirection>.size,
                                value: dirPtr))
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
        let widths = FontWidthTable.letters(of: font).widths
        let (letter, square) = (widths[Int(UInt8(ascii: "o"))], Float(font.pointSize))
        var (left, length) = (Float(width), 0)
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
