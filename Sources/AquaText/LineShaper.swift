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
        // Without this, Core Text can end lines too early in text of more than 10,240 characters.
        let options = [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary
        return CTTypesetterCreateWithAttributedStringAndOptions(text, options) ?? CTTypesetterCreateWithAttributedString(text)
    }()
    private let text: NSAttributedString

    /// `range` is in a text line that runs from right to left if `isRTL`.
    init(_ range: Range<Int>, of prepared: PreparedText, isRTL: Bool) {
        self.range = range
        text = StyledText.attributedSlice(
            of: prepared.string, range: range, runs: prepared.runs, baseWritingDirection: isRTL ? .rightToLeft : .leftToRight)
    }

    /// The text line in `range`.
    static func textLine(_ range: Range<Int>, of prepared: PreparedText, isRTL: Bool) -> LineShaper {
        let key = NSNumber(value: prepared.cacheID << 32 | UInt64(range.lowerBound))
        return kept.withLock { kept in
            if let known = kept.object(forKey: key) { return known }
            let shaped = LineShaper(range, of: prepared, isRTL: isRTL)
            kept.setObject(shaped, forKey: key, cost: min(range.count, keptLength / 2))
            return shaped
        }
    }

    /// What `line` is cut from.
    static func around(_ line: TextLine, of prepared: PreparedText) -> LineShaper {
        let textLine = prepared.textLine(around: line.range)
        guard textLine.count <= maxLength || prepared.hasBiDiUnits(in: textLine) else {
            return LineShaper(line.range, of: prepared, isRTL: false)
        }
        return Self.textLine(textLine, of: prepared, isRTL: line.bidiIsRTL)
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
    /// The text between two line breaks that `line` is in, which decides its order.
    func textLine(around line: Range<Int>) -> Range<Int> {
        let string = string
        func endsTextLine(_ offset: Int) -> Bool { TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: offset - 1)) }
        var (start, end) = (line.lowerBound, line.upperBound)
        while start > 0, !endsTextLine(start) { start -= 1 }
        while end < length, end == start || !endsTextLine(end) { end += 1 }
        if end < length, end > 0, string.character(at: end - 1) == 0x0D, string.character(at: end) == 0x0A { end += 1 }
        return start..<end
    }

    func hasBiDiUnits(in range: Range<Int>) -> Bool {
        hasBiDiUnits && string.units(in: range).contains(where: TextLayoutEngine.isBiDiCodeUnit)
    }
}
