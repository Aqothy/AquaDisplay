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

    // Matches Apple's composed character sequences plus UAX #29 GB3 (CR x LF) and GB4 controls.
    /// Returns whether UTF-16 offset `index` begins a grapheme cluster boundary in `string`.
    package static func startsCluster(_ string: NSString, at index: Int) -> Bool {
        if index == 0 { return true }
        let prev = string.character(at: index - 1)
        if prev == 0x0D, index < string.length, string.character(at: index) == 0x0A {
            return false
        }
        return endsCluster(prev)
            || CFStringGetRangeOfComposedCharactersAtIndex(string, index).location == index
    }

    /// Returns the UTF-16 range of the grapheme cluster containing `index` in `string`.
    ///
    /// Control characters form single-unit clusters (except CRLF pairs) so caret navigation never
    /// merges them with neighboring characters.
    package static func clusterRange(in string: NSString, at index: Int) -> NSRange {
        guard index >= 0, index < string.length else { return NSRange(location: index, length: 0) }
        let unit = string.character(at: index)
        if unit == 0x0D, index + 1 < string.length, string.character(at: index + 1) == 0x0A {
            return NSRange(location: index, length: 2)
        }
        if unit == 0x0A, index > 0, string.character(at: index - 1) == 0x0D {
            return NSRange(location: index - 1, length: 2)
        }
        if endsCluster(unit) { return NSRange(location: index, length: 1) }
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
    /// reordering. A superset of the units of every right-to-left character in
    /// ``strongClassRuns`` and every explicit directional control.
    static func isBiDiCodeUnit(_ u: unichar) -> Bool {
        (u >= 0x0590 && u <= 0x08FF) || (u >= 0x200E && u <= 0x200F) || (u >= 0x202A && u <= 0x202E)
            || (u >= 0x2066 && u <= 0x2069) || (u >= 0xD802 && u <= 0xD803)
            || (u >= 0xD83A && u <= 0xD83B)
            // Apple assigns right-to-left classes to some of its private-use characters.
            || (u >= 0xF882 && u <= 0xF89E)
            || (u >= 0xFB1D && u <= 0xFDFF) || (u >= 0xFE70 && u <= 0xFEFE)
    }

    /// Whether `scalar` is strong right-to-left (`true`), strong left-to-right (`false`), or
    /// neither (`nil`), by its bidi class in ``strongClassRuns``.
    static func strongDirection(of scalar: UInt32) -> Bool? {
        var (low, high) = (0, strongClassRuns.count)
        // The last run starting at or before `scalar`.
        while high - low > 1 {
            let mid = (low + high) / 2
            if strongClassRuns[mid] >> 2 <= scalar { low = mid } else { high = mid }
        }
        switch strongClassRuns[low] & 3 {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    /// Resolves whether the paragraph starting at UTF-16 offset `start` is right-to-left by its
    /// first strong character (UAX #9 P2/P3), as Core Text does: the scan stops at the paragraph's
    /// end and skips text inside isolates. A paragraph without one is left-to-right.
    static func paragraphIsRTL(_ string: NSString, startingAt start: Int) -> Bool {
        let length = string.length
        var isolateDepth = 0
        var i = max(0, start)
        while i < length {
            let u = string.character(at: i)
            if isBiDiParagraphSeparator(u) { return false }
            var scalar = UInt32(u)
            i += 1
            if UTF16.isLeadSurrogate(u), i < length, UTF16.isTrailSurrogate(string.character(at: i)) {
                scalar = 0x10000 + (UInt32(u - 0xD800) << 10) + UInt32(string.character(at: i) - 0xDC00)
                i += 1
            }
            switch scalar {
            case 0x2066...0x2068: isolateDepth += 1  // LRI, RLI, FSI
            case 0x2069: isolateDepth = max(0, isolateDepth - 1)  // PDI
            default:
                if isolateDepth == 0, let isRTL = strongDirection(of: scalar) { return isRTL }
            }
        }
        return false
    }

    static let unboundedWidth: CGFloat = 1e9

    static func hasFiniteWidth(_ width: CGFloat) -> Bool {
        width.isFinite && width < unboundedWidth
    }

    /// Where Core Text starts the line. One that wraps can still be wider than its room, at a letter that
    /// doesn't fit or, right to left, at a tab. It then starts before the room does.
    static func lineOriginX(
        indent: CGFloat, lineWidth: CGFloat, availableWidth: CGFloat, isRTL: Bool, wraps: Bool,
        alignment: TextAlignment
    ) -> CGFloat {
        guard hasFiniteWidth(availableWidth) else { return indent }
        let room = availableWidth - indent - lineWidth
        let shift = wraps ? room : max(0, room)
        return switch alignment {
        case .natural, .justified: isRTL ? indent + shift : indent
        case .leading: indent
        case .center: indent + shift / 2
        case .trailing: indent + shift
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
                includeStyleIndex: includeStyleIndex
            ).line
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

    /// Visual x-origin of the leftmost glyph run in `ctLine`, accounting for Core Text's negative
    /// left shift on RTL lines with trailing spaces (while leaving unshifted RTL trailing tabs at `lineX`).
    @inline(__always)
    static func visualStartX(of ctLine: CTLine, lineX: CGFloat, isRTL: Bool) -> CGFloat {
        guard isRTL else { return lineX }
        let totalW = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        return lineX - CGFloat(CTLineGetPenOffsetForFlush(ctLine, 1.0, totalW))
    }

    /// Explicit baseline shift (`kCTBaselineOffsetAttributeName`) on `run`, ignoring GPOS mark
    /// attachment offsets.
    @inline(__always)
    static func baselineOffset(of run: CTRun) -> CGFloat {
        let attrs = CTRunGetAttributes(run) as NSDictionary
        guard let num = attrs[kCTBaselineOffsetAttributeName as String] as? NSNumber else { return 0 }
        return CGFloat(num.doubleValue)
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

    /// The text in `range` cut to `availableWidth` with a token at its end. It is filled if the text alone is
    /// wider than that, so more text wouldn't change it.
    static func truncatedCTLine(
        for prepared: PreparedText,
        range: Range<Int>,
        availableWidth: CGFloat,
        baseWritingDirection: CTWritingDirection?,
        colors: (any TextColorResolving)?,
        includeStyleIndex: Bool
    ) -> (line: CTLine, isFilled: Bool) {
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

        // Core Text adds baseLine's trailing whitespace to CTLineCreateTruncatedLine's width budget,
        // and hard-break truncation also trims trailing spaces before appending the token.
        var trimmedEnd = range.upperBound
        while trimmedEnd > range.lowerBound {
            let u = ns.character(at: trimmedEnd - 1)
            if FontWidthTable.isTrailingWhitespace(u) || FontWidthTable.isTrailingIgnorable(u) {
                trimmedEnd -= 1
            } else {
                break
            }
        }
        let trimmedRange = range.lowerBound..<trimmedEnd
        let baseAttr = StyledText.attributedSlice(
            of: ns, range: trimmedRange, runs: runs, colors: colors,
            includeStyleIndex: includeStyleIndex, baseWritingDirection: baseWritingDirection)
        let baseLine = CTLineCreateWithAttributedString(baseAttr)

        let isRTL = baseWritingDirection == .rightToLeft
        let finiteLimit = hasFiniteWidth(availableWidth)
        if finiteLimit, LineFitter.visibleWidth(of: baseLine, isRTL: isRTL) > Double(availableWidth) {
            let sampleOffset: Int
            if let first = run(at: trimmedRange.lowerBound, in: runs),
                first.range.upperBound >= trimmedRange.upperBound
            {
                sampleOffset = trimmedRange.lowerBound
            } else {
                let cut = CTLineGetStringIndexForPosition(
                    baseLine, CGPoint(x: max(0, availableWidth), y: 0))
                let localSample =
                    cut > 0 && cut != kCFNotFound
                    ? min(cut - 1, max(0, trimmedRange.count - 1))
                    : 0
                sampleOffset = trimmedRange.lowerBound + localSample
            }
            let tokenLine = makeToken(samplingAt: sampleOffset)?.1
            let line =
                CTLineCreateTruncatedLine(baseLine, Double(availableWidth), .end, tokenLine)
                ?? tokenLine ?? baseLine
            return (line, true)
        }

        // Hard-break truncation: the line fits on its own, so append the token.
        let sampleOffset = trimmedEnd > range.lowerBound ? trimmedEnd - 1 : range.lowerBound
        guard let (tokenAttr, tokenLine) = makeToken(samplingAt: sampleOffset) else {
            return (baseLine, false)
        }
        let combined = NSMutableAttributedString(attributedString: baseAttr)
        combined.append(tokenAttr)
        let combinedLine = CTLineCreateWithAttributedString(combined)
        if finiteLimit, LineFitter.visibleWidth(of: combinedLine, isRTL: isRTL) > Double(availableWidth) {
            let line = CTLineCreateTruncatedLine(combinedLine, Double(availableWidth), .end, tokenLine)
            return (line ?? tokenLine, false)
        }
        return (combinedLine, false)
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

    static func caretOffsets(
        of line: CTLine, range: Range<Int>, string: NSString, indent: CGFloat, width: CGFloat,
        isRTL: Bool = false
    ) -> [CGFloat] {
        var offsets = [CGFloat](repeating: .nan, count: range.count + 1)
        let start = range.lowerBound
        let strLen = string.length
        CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
            let targetIndex = leadingEdge ? index : index + 1
            let position = targetIndex - start
            guard offsets.indices.contains(position) else { return }
            guard leadingEdge || offsets[position].isNaN else { return }
            if targetIndex < strLen, !startsCluster(string, at: targetIndex) { return }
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
