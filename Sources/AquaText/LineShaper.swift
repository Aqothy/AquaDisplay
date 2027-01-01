import CoreGraphics
import CoreText
import Foundation
import Synchronization

/// A text line, up to its line break, as Core Text shapes it. It stays for the widths, colors, and carets to come, as
/// shaping takes longer than all that is done with it.
///
/// Where text runs in both directions, the order of a line's text also depends on the text around it, as numbers and
/// punctuation take their direction from the letters beside them. So lines are cut from their whole text line.
final class LineShaper: @unchecked Sendable {
    /// Core Text goes through all of the text for each line, and takes far longer for long text in some scripts.
    static let maxLength = 2_048
    /// How many characters stay shaped: more than a window shows, and at most 10 MB.
    private static let keptLength = 32_768
    private static let kept: Mutex<NSCache<NSNumber, LineShaper>> = {
        let cache = NSCache<NSNumber, LineShaper>()
        cache.totalCostLimit = keptLength
        return Mutex(cache)
    }()

    let range: Range<Int>
    // Core Text allows one thread at a time to use a typesetter and the lines cut from it.
    private let lock = NSLock()
    /// The first thread that needs it makes it, and all others that draw a part of the same text line wait.
    private lazy var typesetter: CTTypesetter = {
        let options = [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary
        return (findsLineEnds ? CTTypesetterCreateWithAttributedStringAndOptions(text, options) : nil)
            ?? CTTypesetterCreateWithAttributedString(text)
    }()
    private let text: NSAttributedString
    private let findsLineEnds: Bool

    /// `range` is in a text line that runs from right to left if `isRTL`. In text of more than 10,240 characters, Core Text
    /// can end lines too early, unless it `findsLineEnds`. That takes it a second for 64,000 characters of Arabic.
    init(_ range: Range<Int>, of prepared: PreparedText, isRTL: Bool, findsLineEnds: Bool = false) {
        (self.range, self.findsLineEnds) = (range, findsLineEnds)
        text = StyledText.attributedSlice(
            of: prepared.string, range: range, runs: prepared.runs, baseWritingDirection: isRTL ? .rightToLeft : .leftToRight)
    }

    /// All of `textLine`.
    static func whole(_ textLine: PreparedText.TextLineInfo, of prepared: PreparedText) -> LineShaper {
        let range = textLine.range
        let key = NSNumber(value: prepared.cacheID << 32 | UInt64(range.lowerBound))
        return kept.withLock { kept in
            if let known = kept.object(forKey: key) { return known }
            let shaped = LineShaper(range, of: prepared, isRTL: textLine.isRTL)
            kept.setObject(shaped, forKey: key, cost: min(range.count, keptLength / 2))
            return shaped
        }
    }

    /// What `line` is cut from.
    static func around(_ line: TextLine, of prepared: PreparedText) -> LineShaper {
        let textLine = prepared.textLine(at: line.range.lowerBound)
        return textLine.range.count <= maxLength || textLine.hasBiDiUnits
            ? whole(textLine, of: prepared) : LineShaper(line.range, of: prepared, isRTL: false)
    }

    func withTypesetter<Result>(_ body: (CTTypesetter) -> Result) -> Result { lock.withLock { body(typesetter) } }

    /// The line with the characters in `range` of the whole text.
    func withLine<Result>(_ range: Range<Int>, _ body: (CTLine) -> Result) -> Result {
        withTypesetter {
            body(CTTypesetterCreateLine($0, CFRange(location: range.lowerBound - self.range.lowerBound, length: range.count)))
        }
    }
}

extension PreparedText {
    /// The text between two line breaks, which decides the order of each line in it.
    struct TextLineInfo {
        var range = 0..<0
        var hasBiDiUnits = false
        var isRTL = false
    }

    /// The text line that the character at `offset` is in.
    func textLine(at offset: Int) -> TextLineInfo {
        // Going through a long one for each of its lines took longer than to draw them.
        let last = lastTextLine.withLock { $0 }
        if last.range.contains(offset) { return last }
        let string = string
        func endsTextLine(_ offset: Int) -> Bool { TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: offset - 1)) }
        var (start, end) = (offset, min(offset + 1, length))
        while start > 0, !endsTextLine(start) { start -= 1 }
        while end < length, !endsTextLine(end) { end += 1 }
        if end < length, end > 0, string.character(at: end - 1) == 0x0D, string.character(at: end) == 0x0A { end += 1 }
        let hasBiDiUnits = hasBiDiUnits && string.units(in: start..<end).contains(where: TextLayoutEngine.isBiDiCodeUnit)
        let found = TextLineInfo(
            range: start..<end, hasBiDiUnits: hasBiDiUnits,
            isRTL: hasBiDiUnits && TextLayoutEngine.paragraphIsRTL(string, startingAt: start))
        lastTextLine.withLock { $0 = found }
        return found
    }
}
