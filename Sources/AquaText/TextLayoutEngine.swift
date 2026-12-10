public import CoreGraphics
import CoreText
package import Foundation

/// Configuration controlling wrapping, line height, direction alignment, and truncation in
/// ``PreparedText`` and ``TextLayoutEngine``.
public struct TextLayoutOptions: Equatable, Sendable {
    /// Extra vertical space inserted between consecutive lines of the same paragraph, in points.
    ///
    /// Ignored when ``fixedLineHeight`` is set.
    public var lineSpacing: CGFloat
    /// Whether lines wrap to fit the target column width.
    ///
    /// When `false`, lines break only at explicit newline characters.
    public var wraps: Bool
    /// Optional uniform line height in points, overriding each font's natural ascent and descent.
    public var fixedLineHeight: CGFloat?
    /// Whether right-to-left paragraphs using ``TextAlignment/natural`` right-align within the
    /// available column width.
    public var alignsRTLToWidth: Bool
    /// Maximum number of visual lines to emit, or `0` for unlimited lines.
    ///
    /// When positive and the text exceeds this limit, the final visible line is tail-truncated
    /// using ``truncationToken``, and ``TextLayout/isTruncated`` is set to `true`.
    public var maximumNumberOfLines: Int
    /// Suffix inserted when truncating the final line under ``maximumNumberOfLines``.
    ///
    /// Defaults to the horizontal ellipsis (`"\u{2026}"`). Pass `""` to clip without a marker.
    public var truncationToken: String

    /// Creates layout options. Negative `maximumNumberOfLines` values are clamped to `0`.
    public init(
        lineSpacing: CGFloat = 0,
        wraps: Bool = true,
        fixedLineHeight: CGFloat? = nil,
        alignsRTLToWidth: Bool = true,
        maximumNumberOfLines: Int = 0,
        truncationToken: String = "\u{2026}"
    ) {
        self.lineSpacing = lineSpacing
        self.wraps = wraps
        self.fixedLineHeight = fixedLineHeight
        self.alignsRTLToWidth = alignsRTLToWidth
        self.maximumNumberOfLines = max(0, maximumNumberOfLines)
        self.truncationToken = truncationToken
    }
}

/// Entry points for one-shot text layout along with Unicode cluster, BiDi, and Core Text caret helpers.
public enum TextLayoutEngine {
    /// Measures and wraps `text` to `width` in one call.
    ///
    /// If you will refit the same text at multiple widths (such as during live resize), keep the
    /// resulting ``TextLayout/prepared`` or call ``TextLayout/resized(toWidth:)`` instead of
    /// calling this repeatedly.
    ///
    /// - Parameters:
    ///   - text: The attributed text to lay out.
    ///   - width: Maximum column width in points.
    ///   - options: Wrapping, spacing, line limit, and truncation options.
    ///   - previous: Optional prior ``PreparedText`` to reuse unchanged leading paragraphs during
    ///     streaming updates.
    public static func layout(
        _ text: StyledText, width: CGFloat, options: TextLayoutOptions = TextLayoutOptions(),
        previous: PreparedText? = nil
    ) -> TextLayout {
        guard text.length > 0 else { return .empty }
        return PreparedText(text, options: options, previous: previous).fit(width: width)
    }

    // Matches Apple's composed character sequences plus UAX #29 GB4 control boundaries.
    /// Returns whether UTF-16 offset `index` begins a grapheme cluster boundary in `string`.
    package static func startsCluster(_ string: NSString, at index: Int) -> Bool {
        index == 0 || endsCluster(string.character(at: index - 1))
            || CFStringGetRangeOfComposedCharactersAtIndex(string, index).location == index
    }

    /// Returns the UTF-16 range of the grapheme cluster containing `index` in `string`.
    ///
    /// Control characters always form single-unit clusters so caret navigation never merges them
    /// with neighboring characters.
    package static func clusterRange(in string: NSString, at index: Int) -> NSRange {
        guard index >= 0, index < string.length else { return NSRange(location: index, length: 0) }
        if endsCluster(string.character(at: index)) { return NSRange(location: index, length: 1) }
        var range = string.rangeOfComposedCharacterSequence(at: index)
        while range.location < index, endsCluster(string.character(at: range.location)) {
            range.location += 1
            range.length -= 1
        }
        return range
    }

    /// Expands `range` outward to the nearest grapheme cluster boundaries in `string`.
    package static func clusterRange(in string: NSString, for range: NSRange) -> NSRange {
        guard range.length > 0 else { return range }
        let start = clusterRange(in: string, at: range.location).location
        let end = NSMaxRange(clusterRange(in: string, at: NSMaxRange(range) - 1))
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Returns whether `unit` is a mandatory line break character (LF, VT, FF, CR, NEL, LS, or PS).
    static func endsLine(_ unit: unichar) -> Bool {
        switch unit {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }

    @inline(__always)
    static func isBiDiParagraphSeparator(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x85 || unit == 0x2029
    }

    static func endsCluster(_ unit: unichar) -> Bool {
        unit < 0x20 || (unit >= 0x7F && unit <= 0x9F) || unit == 0x2028 || unit == 0x2029
    }

    /// Returns whether `u` falls in a Unicode block or format range that can trigger right-to-left
    /// reordering.
    static func isBiDiCodeUnit(_ u: unichar) -> Bool {
        (u >= 0x0590 && u <= 0x08FF) || (u >= 0x200E && u <= 0x200F) || (u >= 0x202A && u <= 0x202E)
            || (u >= 0x2066 && u <= 0x2069) || (u >= 0xD802 && u <= 0xD803)
            || (u >= 0xD83A && u <= 0xD83B)
            || (u >= 0xFB1D && u <= 0xFDFF) || (u >= 0xFE70 && u <= 0xFEFC)
    }

    @inline(__always)
    private static func strongDirection(of u: unichar) -> Bool? {
        if endsLine(u) || (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) { return false }
        if u >= 0x0590 {
            if u == 0x061C || u == 0x200F || u == 0xD802 || u == 0xD803 || u == 0xD83A
                || u == 0xD83B
                || (u >= 0xFB1D && u <= 0xFDFF) || (u >= 0xFE70 && u <= 0xFEFC)
            {
                return true
            }
            if u <= 0x08FF { return UnicodeScalar(u)?.properties.isAlphabetic == true ? true : nil }
            if u == 0x200E || UnicodeScalar(u)?.properties.isAlphabetic == true { return false }
        } else if u >= 0x00C0, UnicodeScalar(u)?.properties.isAlphabetic == true {
            return false
        }
        return nil
    }

    /// Resolves whether the paragraph starting at UTF-16 offset `start` is right-to-left using
    /// UAX #9 P2/P3 first-strong-character detection, stopping at any line break.
    static func paragraphIsRTL(_ string: NSString, startingAt start: Int) -> Bool {
        scanIsRTL(string, startingAt: start, bidiParagraph: false)
    }

    static func bidiParagraphIsRTL(_ string: NSString, startingAt start: Int) -> Bool {
        scanIsRTL(string, startingAt: start, bidiParagraph: true)
    }

    private static func scanIsRTL(_ string: NSString, startingAt start: Int, bidiParagraph: Bool)
        -> Bool
    {
        let length = string.length
        var i = max(0, start)
        while i < length {
            let u = string.character(at: i)
            if bidiParagraph {
                if isBiDiParagraphSeparator(u) { return false }
                if endsLine(u) {
                    i += 1
                    continue
                }
                if u >= 0xD800 && u <= 0xDBFF, i + 1 < length {
                    let lo = string.character(at: i + 1)
                    if lo >= 0xDC00 && lo <= 0xDFFF {
                        let cp = 0x10000 + ((UInt32(u - 0xD800) << 10) | UInt32(lo - 0xDC00))
                        if (cp >= 0x10800 && cp <= 0x10FFF) || (cp >= 0x1E800 && cp <= 0x1EFFF) {
                            return true
                        }
                        if UnicodeScalar(cp)?.properties.isAlphabetic == true { return false }
                        i += 2
                        continue
                    }
                }
            }
            if let isRTL = strongDirection(of: u) { return isRTL }
            i += 1
        }
        return false
    }

    /// Widths from this many points up mean "unbounded", as callers pass huge values for it.
    static let unboundedWidth: CGFloat = 1e9

    static func hasFiniteWidth(_ width: CGFloat) -> Bool {
        width.isFinite && width < unboundedWidth
    }

    /// Computes the horizontal origin x-coordinate of a line given its indent, visible width,
    /// available column width, resolved BiDi direction, and alignment.
    static func lineOriginX(
        indent: CGFloat, lineWidth: CGFloat, availableWidth: CGFloat, isRTL: Bool,
        alignment: TextAlignment = .natural
    ) -> CGFloat {
        let finiteWidth = hasFiniteWidth(availableWidth)
        switch alignment {
        case .natural, .justified:
            return isRTL && finiteWidth ? max(indent, availableWidth - lineWidth) : indent
        case .leading:
            return indent
        case .center:
            guard finiteWidth else { return indent }
            return indent + max(0, (availableWidth - indent - lineWidth) / 2)
        case .trailing:
            guard finiteWidth else { return indent }
            return max(indent, availableWidth - lineWidth)
        }
    }

    static func shapedCTLine(
        for prepared: PreparedText,
        line: TextLine,
        layoutWidth: CGFloat,
        colors: (any TextColorResolving)?,
        includeStyleIndex: Bool
    ) -> CTLine {
        let baseDir: CTWritingDirection? =
            if prepared.paragraphs.indices.contains(line.paragraphIndex),
                prepared.paragraphs[line.paragraphIndex].hasBiDiUnits
            {
                line.bidiIsRTL ? .rightToLeft : .leftToRight
            } else {
                nil
            }
        if line.isTruncated {
            let lineAvailW = lineAvailableWidth(
                for: line, in: prepared, layoutWidth: layoutWidth)
            return truncatedCTLine(
                for: prepared, range: line.range, availableWidth: lineAvailW,
                baseWritingDirection: baseDir, colors: colors,
                includeStyleIndex: includeStyleIndex)
        }
        let attr = StyledText.attributedSlice(
            of: prepared.text as NSString, range: line.range, runs: prepared.runs, colors: colors,
            includeStyleIndex: includeStyleIndex, baseWritingDirection: baseDir)
        let ctLine = CTLineCreateWithAttributedString(attr)
        if line.isJustified, line.width > 0 {
            return CTLineCreateJustifiedLine(ctLine, 1.0, Double(line.width)) ?? ctLine
        }
        return ctLine
    }

    static func lineAvailableWidth(
        for line: TextLine, in prepared: PreparedText, layoutWidth: CGFloat
    ) -> CGFloat {
        guard hasFiniteWidth(layoutWidth) else { return layoutWidth }
        let para = prepared.paragraphs[line.paragraphIndex]
        let indent = line.isParagraphStart ? para.styled.firstLineIndent : para.styled.headIndent
        return max(1, layoutWidth - indent)
    }

    private static let clearColor = CGColor(gray: 0, alpha: 0)

    static func truncatedCTLine(
        for prepared: PreparedText,
        range: Range<Int>,
        availableWidth: CGFloat,
        baseWritingDirection: CTWritingDirection?,
        colors: (any TextColorResolving)?,
        includeStyleIndex: Bool
    ) -> CTLine {
        let ns = prepared.text as NSString
        let runs = prepared.runs
        let tokenString = prepared.options.truncationToken

        func makeToken(samplingAt offset: Int) -> (NSAttributedString, CTLine)? {
            guard !tokenString.isEmpty, let sampleRun = run(at: offset, in: runs) else {
                return nil
            }
            let attr = makeTokenAttributedString(
                tokenString, run: sampleRun, colors: colors,
                baseWritingDirection: baseWritingDirection)
            return (attr, CTLineCreateWithAttributedString(attr))
        }

        let baseAttr = StyledText.attributedSlice(
            of: ns, range: range, runs: runs, colors: colors,
            includeStyleIndex: includeStyleIndex, baseWritingDirection: baseWritingDirection)
        let baseLine = CTLineCreateWithAttributedString(baseAttr)

        let finiteLimit = hasFiniteWidth(availableWidth)
        if finiteLimit, LineFitter.visibleWidth(of: baseLine) > Double(availableWidth) {
            let sampleOffset: Int
            if let first = run(at: range.lowerBound, in: runs),
                first.range.upperBound >= range.upperBound
            {
                sampleOffset = range.lowerBound
            } else {
                let cut = CTLineGetStringIndexForPosition(
                    baseLine, CGPoint(x: max(0, availableWidth), y: 0))
                let localSample =
                    cut > 0 && cut != kCFNotFound
                    ? min(cut - 1, max(0, range.count - 1))
                    : 0
                sampleOffset = range.lowerBound + localSample
            }
            let tokenLine = makeToken(samplingAt: sampleOffset)?.1
            return CTLineCreateTruncatedLine(baseLine, Double(availableWidth), .end, tokenLine)
                ?? tokenLine ?? baseLine
        }

        // Hard-break truncation: the line fits on its own, so trim trailing spaces and append the token.
        var trimmedEnd = range.upperBound
        while trimmedEnd > range.lowerBound {
            let u = ns.character(at: trimmedEnd - 1)
            if u == 0x20 || u == 0x09 {
                trimmedEnd -= 1
            } else {
                break
            }
        }
        let sampleOffset = trimmedEnd > range.lowerBound ? trimmedEnd - 1 : range.lowerBound
        guard let (tokenAttr, tokenLine) = makeToken(samplingAt: sampleOffset) else {
            return baseLine
        }
        let trimmedRange = range.lowerBound..<trimmedEnd
        let combined = NSMutableAttributedString(
            attributedString: trimmedRange == range
                ? baseAttr
                : StyledText.attributedSlice(
                    of: ns, range: trimmedRange, runs: runs, colors: colors,
                    includeStyleIndex: includeStyleIndex, baseWritingDirection: baseWritingDirection))
        combined.append(tokenAttr)
        let combinedLine = CTLineCreateWithAttributedString(combined)
        if finiteLimit, LineFitter.visibleWidth(of: combinedLine) > Double(availableWidth) {
            return CTLineCreateTruncatedLine(combinedLine, Double(availableWidth), .end, tokenLine)
                ?? tokenLine
        }
        return combinedLine
    }

    private static func run(at offset: Int, in runs: [StyledRun]) -> StyledRun? {
        guard !runs.isEmpty else { return nil }
        var low = 0
        var high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if runs[mid].range.upperBound <= offset { low = mid + 1 } else { high = mid }
        }
        return low < runs.count ? runs[low] : runs.last
    }

    private static func makeTokenAttributedString(
        _ token: String,
        run: StyledRun,
        colors: (any TextColorResolving)?,
        baseWritingDirection: CTWritingDirection?
    ) -> NSAttributedString {
        guard let attributed = CFAttributedStringCreateMutable(nil, token.utf16.count) else {
            return NSAttributedString(string: token)
        }
        let cfToken = token as CFString
        let cfRange = CFRange(location: 0, length: CFStringGetLength(cfToken))
        CFAttributedStringBeginEditing(attributed)
        CFAttributedStringReplaceString(attributed, CFRange(location: 0, length: 0), cfToken)
        CFAttributedStringSetAttribute(attributed, cfRange, kCTFontAttributeName, run.font.font)
        if let colors {
            let cgColor = colors.resolve(run.style.color) ?? clearColor
            CFAttributedStringSetAttribute(
                attributed, cfRange, kCTForegroundColorAttributeName, cgColor)
        }
        if run.style.baselineOffset != 0 {
            CFAttributedStringSetAttribute(
                attributed, cfRange, kCTBaselineOffsetAttributeName,
                NSNumber(value: Double(run.style.baselineOffset)))
        }
        if let pStyle = StyledText.paragraphStyle(
            tabInterval: 0, baseWritingDirection: baseWritingDirection)
        {
            CFAttributedStringSetAttribute(
                attributed, cfRange, kCTParagraphStyleAttributeName, pStyle)
        }
        CFAttributedStringEndEditing(attributed)
        return attributed as NSAttributedString
    }

    static func needsCoreTextCarets(_ run: CTRun) -> Bool {
        !CTRunGetStatus(run).isDisjoint(with: [.rightToLeft, .nonMonotonic])
    }

    /// Computes layout-space caret x-positions for every UTF-16 offset in `range` on `line`.
    ///
    /// Returns an array with `range.count + 1` elements aligned to `indent`. Offsets inside a
    /// grapheme cluster repeat the cluster's leading caret position.
    static func caretOffsets(
        of line: CTLine, range: Range<Int>, string: NSString, indent: CGFloat, width: CGFloat,
        isRTL: Bool = false
    ) -> [CGFloat] {
        enumeratedCaretOffsets(
            of: line, range: range, string: string, indent: indent, width: width, isRTL: isRTL)
    }

    /// Enumerates Core Text caret offsets for `line` over `range`, optionally snapping non-cluster
    /// interior offsets when `string` is supplied.
    static func enumeratedCaretOffsets(
        of line: CTLine, range: Range<Int>, string: NSString? = nil, indent: CGFloat, width: CGFloat,
        isRTL: Bool = false
    ) -> [CGFloat] {
        var offsets = [CGFloat](repeating: .nan, count: range.count + 1)
        let start = range.lowerBound
        let strLen = string?.length ?? 0
        CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
            let targetIndex = leadingEdge ? index : index + 1
            let position = targetIndex - start
            guard offsets.indices.contains(position) else { return }
            guard leadingEdge || offsets[position].isNaN else { return }
            if let string, targetIndex < strLen, !startsCluster(string, at: targetIndex) { return }
            offsets[position] = indent + CGFloat(offset)
        }
        var last = isRTL ? indent + width : indent
        for i in offsets.indices {
            if offsets[i].isNaN {
                offsets[i] =
                    i == offsets.count - 1
                    ? (isRTL ? min(last, indent) : max(last, indent + width))
                    : last
            }
            last = offsets[i]
        }
        return offsets
    }
}
