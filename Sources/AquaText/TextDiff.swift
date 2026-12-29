public import CoreGraphics
import Foundation

/// Incremental diff utilities used to skip redrawing unchanged prefixes of streaming text.
public enum TextDiff {
    /// Returns the height in points from the top of `before` and `after` whose rendered pixels are
    /// guaranteed to be identical.
    ///
    /// Returns `.infinity` when every line is the same, whatever a line limit hides. Otherwise ends
    /// above everything the first differing line can paint, including accents past its top. So it is
    /// negative when those can rise into what is above the text.
    public static func unchangedHeight(_ before: TextLayout, _ after: TextLayout) -> CGFloat {
        if before.prepared === after.prepared && before.availableWidth == after.availableWidth {
            return .infinity
        }
        let overhang = max(before.prepared.overhang.above, after.prepared.overhang.above)
        guard before.prepared.options == after.prepared.options else { return -overhang }

        let firstDiffUTF16 =
            before.prepared === after.prepared ? Int.max : firstDifferingUTF16(before.prepared, after.prepared)
        /// The top of line `index`, the first that differs. Where text runs in both directions, a change can turn the
        /// text above it around too, so there the top of its paragraph.
        func top(ofLine index: Int, _ line: TextLine) -> CGFloat {
            guard firstDiffUTF16 != .max else { return line.top }
            let string = before.prepared.text as NSString
            var first = index
            while first > 0, case let above = before.lines[first - 1], !above.range.isEmpty,
                [before, after].contains(where: { $0.prepared.paragraphs[above.paragraphIndex].hasBiDiUnits }),
                !TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: above.range.upperBound - 1))
            { first -= 1 }
            return first < index ? before.lines[first].top : line.top
        }
        let shared = min(before.lines.count, after.lines.count)
        for index in 0..<shared {
            let old = before.lines[index]
            let new = after.lines[index]
            // An empty line's ellipsis looks like the character after it.
            let drawnEnd = old.range.upperBound + (old.isTruncated && old.range.isEmpty ? 1 : 0)
            // A line that is cut shows as much as fits.
            let isCutAlike = !old.isTruncated || before.availableWidth == after.availableWidth
            guard old == new, isCutAlike, drawnEnd <= firstDiffUTF16 else {
                return top(ofLine: index, old.top < new.top ? old : new) - overhang
            }
        }
        if before.lines.count == after.lines.count { return .infinity }
        let extra = shared < before.lines.count ? before.lines[shared] : after.lines[shared]
        return top(ofLine: shared, extra) - overhang
    }

    /// Where the text or its style first differs, or `Int.max` if neither does.
    private static func firstDifferingUTF16(_ a: PreparedText, _ b: PreparedText) -> Int {
        let text = firstDifferingUTF16(a.text, b.text)
        guard let run = zip(a.runs, b.runs).first(where: { $0 != $1 }) else {
            let extra = (a.runs.count < b.runs.count ? b.runs[a.runs.count...] : a.runs[b.runs.count...]).first
            return min(text, extra?.range.lowerBound ?? .max)
        }
        var longer = run.0
        longer.range = run.1.range
        // One that only got longer or shorter differs from where the shorter one ends.
        return longer == run.1 && run.0.range.lowerBound == run.1.range.lowerBound
            ? min(text, run.0.range.upperBound, run.1.range.upperBound)
            : min(text, run.0.range.lowerBound, run.1.range.lowerBound)
    }

    /// Where the first character starts that isn't the same in both, or `Int.max` if they are equal.
    static func firstDifferingUTF16(_ a: String, _ b: String) -> Int {
        var (a, b) = (a, b)
        return a.withUTF8 { a in
            b.withUTF8 { b in
                let shared = min(a.count, b.count)
                guard var end = (0..<shared).first(where: { a[$0] != b[$0] }) ?? (a.count == b.count ? nil : shared)
                else { return .max }
                while end > 0, end < a.count, UTF8.isContinuation(a[end]) { end -= 1 }
                return a[..<end].reduce(0) { $0 + (UTF8.isContinuation($1) ? 0 : $1 >= 0xF0 ? 2 : 1) }
            }
        }
    }
}
